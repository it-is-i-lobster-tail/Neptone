@preconcurrency import AVFoundation
import Foundation

// Why AVQueuePlayer rather than AVAudioEngine:
// * Remote and encrypted sources must reach the decoder through AVAssetResourceLoader (the
//   player may never get a network URL). AVPlayer decodes AAC/ALAC/MP3 from such assets
//   directly; AVAudioEngine would need our own demuxer + decoder and streaming buffer logic.
// * Gapless: AVQueuePlayer pre-rolls the next enqueued item and honours the encoder delay and
//   padding metadata (iTunSMPB / edit lists) that the server's AAC/ALAC files carry, so album
//   transitions are gapless without sample-level scheduling. AVAudioEngine only wins for
//   formats with no gapless metadata, which NeptoneD doesn't publish.
// * Rate changes with pitch correction (`audioTimePitchAlgorithm`), AirPlay, route handling
//   and lock-screen integration come for free.

/// Plays through the device using `AVQueuePlayer`.
@MainActor
final class AVPlaybackEngine: PlaybackEngine {
    private(set) var status: PlaybackStatus = .idle
    private(set) var currentItem: PlaybackItem?
    private(set) var rate: Float = 1
    var eventHandler: (@MainActor (PlaybackEvent) -> Void)?

    var currentTime: TimeInterval {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, timeOffset + seconds) : timeOffset
    }

    let player = AVQueuePlayer()
    private let dataProvider: any MediaDataProvider
    private let encryptedFileSource: (@Sendable (URL) -> any ByteSource)?
    private let audioSession: any AudioSessionControlling
    private let streams: (any RemoteStreamOpening)?
    /// Per player item opened from a `RemoteStream`.
    private var streamInfo: [ObjectIdentifier: RemoteStream] = [:]
    /// Source time of the current item's position 0 (non-zero for live streams opened at `t`).
    private var timeOffset: TimeInterval = 0
    private var currentIsLive = false
    /// Bumped by every load, so a stream that opens late doesn't replace a newer item.
    private var loadGeneration = 0

    private var currentAVItem: AVPlayerItem?
    private var nextAVItem: AVPlayerItem?
    private var preparedNext: PlaybackItem?
    /// AVFoundation holds resource-loader delegates weakly; we keep them per player item.
    private var loaders: [ObjectIdentifier: ResourceLoader] = [:]
    private var itemObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var pendingSeek: TimeInterval?
    private var playWhenReady = false
    private var timeObserver: Any?
    private var notificationTokens: [any NSObjectProtocol] = []
    private var timeControlObservation: NSKeyValueObservation?

    init(
        dataProvider: any MediaDataProvider,
        encryptedFileSource: (@Sendable (URL) -> any ByteSource)? = nil,
        audioSession: any AudioSessionControlling = SystemAudioSession(),
        streams: (any RemoteStreamOpening)? = nil,
        timeInterval: TimeInterval = 0.5
    ) {
        self.streams = streams
        self.dataProvider = dataProvider
        self.encryptedFileSource = encryptedFileSource
        self.audioSession = audioSession
        player.actionAtItemEnd = .advance
        player.automaticallyWaitsToMinimizeStalling = true

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: timeInterval, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            let seconds = time.seconds
            MainActor.assumeIsolated { self?.emitTime(seconds) }
        }
        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let finished = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { self?.itemDidPlayToEnd(finished) }
        })
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let value = player.timeControlStatus
            Task { @MainActor in self?.timeControlStatusChanged(value) }
        }
    }

    isolated deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: PlaybackEngine

    func load(_ item: PlaybackItem, at time: TimeInterval, autoplay: Bool) {
        player.pause()
        player.removeAllItems()
        releaseAll()
        currentItem = item
        preparedNext = nil
        nextAVItem = nil
        pendingSeek = time > 0.05 ? time : nil
        playWhenReady = autoplay
        timeOffset = 0
        currentIsLive = false
        loadGeneration += 1

        if case .unavailable(let reason) = item.source {
            currentAVItem = nil
            fail(item.ref, reason)
            return
        }
        if case .remote(let ref, let profile) = item.source, let streams {
            currentAVItem = nil
            setStatus(.loading)
            emit(.time(item.ref, time))
            let generation = loadGeneration
            Task { @MainActor [weak self] in
                do {
                    let stream = try await streams.open(ref, profile: profile, at: time)
                    self?.attach(stream, for: item, requestedTime: time, generation: generation)
                } catch {
                    guard let self, generation == self.loadGeneration else { return }
                    self.fail(item.ref, error.localizedDescription)
                }
            }
            return
        }

        guard let avItem = makePlayerItem(for: item) else {
            fail(item.ref, "Unsupported source")
            return
        }
        currentAVItem = avItem
        player.insert(avItem, after: nil)
        setStatus(.loading)
        emit(.time(item.ref, time))
    }

    func prepareNext(_ item: PlaybackItem?) {
        if let nextAVItem {
            player.remove(nextAVItem)
            release(nextAVItem)
        }
        nextAVItem = nil
        preparedNext = nil
        if let item, case .remote(let ref, let profile) = item.source, let streams {
            // Opened ahead, so the transition stays gapless for seekable streams.
            preparedNext = item
            Task { @MainActor [weak self] in
                guard let stream = try? await streams.open(ref, profile: profile, at: 0),
                      let self, self.preparedNext == item, self.nextAVItem == nil,
                      let currentAVItem = self.currentAVItem else { return }
                let avItem = self.makeStreamItem(stream, for: item)
                guard self.player.canInsert(avItem, after: currentAVItem) else { return }
                self.player.insert(avItem, after: currentAVItem)
                self.nextAVItem = avItem
            }
            return
        }
        guard let item, let currentAVItem, let avItem = makePlayerItem(for: item) else { return }
        guard player.canInsert(avItem, after: currentAVItem) else { return }
        player.insert(avItem, after: currentAVItem)
        nextAVItem = avItem
        preparedNext = item
    }

    func play() {
        guard let currentItem else { return }
        guard let currentAVItem else {
            // A remote stream is still opening.
            playWhenReady = true
            return
        }
        audioSession.activate(forSpokenAudio: currentItem.isSpokenAudio)
        if currentAVItem.status != .readyToPlay || pendingSeek != nil {
            playWhenReady = true
            return
        }
        player.playImmediately(atRate: rate)
    }

    func pause() {
        playWhenReady = false
        player.pause()
        if currentItem != nil { setStatus(.paused) }
    }

    func seek(to time: TimeInterval) {
        guard let currentItem, time.isFinite else { return }
        let target = max(0, time)
        guard let currentAVItem else {
            // A stream still opening: reopen at the new time.
            if case .remote = currentItem.source, streams != nil { load(currentItem, at: target, autoplay: playWhenReady) }
            return
        }
        if currentIsLive {
            // A live transcode can't fetch ranges: seek within what has arrived, otherwise
            // reopen the stream at the target (`?t=`).
            let arrived = currentAVItem.loadedTimeRanges.map(\.timeRangeValue).map {
                (timeOffset + $0.start.seconds)...(timeOffset + $0.end.seconds)
            }
            guard currentAVItem.status == .readyToPlay, arrived.contains(where: { $0.contains(target) }) else {
                let resume = playWhenReady || status == .playing || status == .loading
                load(currentItem, at: target, autoplay: resume)
                return
            }
        }
        guard currentAVItem.status == .readyToPlay else {
            pendingSeek = target
            return
        }
        currentAVItem.seek(to: CMTime(seconds: target - timeOffset, preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        emit(.time(currentItem.ref, target))
    }

    func setRate(_ rate: Float) {
        self.rate = PlaybackRate.clamp(rate)
        player.defaultRate = self.rate
        if player.timeControlStatus != .paused {
            player.rate = self.rate
        }
    }

    func stop() {
        player.pause()
        player.removeAllItems()
        releaseAll()
        currentItem = nil
        currentAVItem = nil
        nextAVItem = nil
        preparedNext = nil
        setStatus(.idle)
    }

    // MARK: Items

    private func attach(_ stream: RemoteStream, for item: PlaybackItem, requestedTime: TimeInterval, generation: Int) {
        guard generation == loadGeneration, currentItem == item else { return }
        let avItem = makeStreamItem(stream, for: item)
        timeOffset = stream.startTime
        currentIsLive = stream.isLive
        // A live stream already starts at the requested time.
        pendingSeek = !stream.isLive && requestedTime > 0.05 ? requestedTime : nil
        currentAVItem = avItem
        player.insert(avItem, after: nil)
    }

    private func makeStreamItem(_ stream: RemoteStream, for item: PlaybackItem) -> AVPlayerItem {
        let avItem: AVPlayerItem
        if let source = stream.liveSource {
            let loader = ResourceLoader(source: source)
            avItem = AVPlayerItem(asset: loader.makeAsset(identifier: "\(item.ref)-live-\(stream.startTime)"))
            loaders[ObjectIdentifier(avItem)] = loader
        } else {
            avItem = AVPlayerItem(asset: AVURLAsset(url: stream.url))
        }
        streamInfo[ObjectIdentifier(avItem)] = stream
        observe(avItem, for: item)
        return avItem
    }

    private func makePlayerItem(for item: PlaybackItem) -> AVPlayerItem? {
        let avItem: AVPlayerItem
        switch item.source {
        case .localFile(let url), .publicPodcast(let url):
            avItem = AVPlayerItem(url: url)
        case .remote(let ref, let profile):
            let loader = ResourceLoader(source: ProviderByteSource(provider: dataProvider, ref: ref, profile: profile))
            avItem = AVPlayerItem(asset: loader.makeAsset(identifier: "\(ref)-\(profile.rawValue)"))
            loaders[ObjectIdentifier(avItem)] = loader
        case .encryptedFile(let url):
            guard let encryptedFileSource else { return nil }
            let loader = ResourceLoader(source: encryptedFileSource(url))
            avItem = AVPlayerItem(asset: loader.makeAsset(identifier: url.lastPathComponent))
            loaders[ObjectIdentifier(avItem)] = loader
        case .unavailable:
            return nil
        }
        observe(avItem, for: item)
        return avItem
    }

    private func observe(_ avItem: AVPlayerItem, for item: PlaybackItem) {
        // Spoken audio keeps its pitch at any speed; time-domain stretching suits speech.
        avItem.audioTimePitchAlgorithm = item.isSpokenAudio ? .timeDomain : .spectral
        let id = ObjectIdentifier(avItem)
        itemObservations[id] = avItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let status = observed.status
            let message = observed.error?.localizedDescription
            Task { @MainActor in self?.itemStatusChanged(id, status: status, error: message) }
        }
    }

    private func release(_ item: AVPlayerItem) {
        let id = ObjectIdentifier(item)
        loaders[id] = nil
        streamInfo[id] = nil
        itemObservations[id]?.invalidate()
        itemObservations[id] = nil
    }

    private func releaseAll() {
        loaders.removeAll()
        streamInfo.removeAll()
        itemObservations.values.forEach { $0.invalidate() }
        itemObservations.removeAll()
    }

    // MARK: Observation

    private func itemStatusChanged(_ id: ObjectIdentifier, status: AVPlayerItem.Status, error: String?) {
        guard let currentItem, let currentAVItem, ObjectIdentifier(currentAVItem) == id else { return }
        switch status {
        case .readyToPlay:
            if let target = pendingSeek {
                pendingSeek = nil
                currentAVItem.seek(to: CMTime(seconds: target - timeOffset, preferredTimescale: 600),
                                   toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    Task { @MainActor in self?.startIfRequested() }
                }
            } else {
                startIfRequested()
            }
        case .failed:
            fail(currentItem.ref, error ?? "Playback failed")
        default:
            break
        }
    }

    private func startIfRequested() {
        if playWhenReady {
            playWhenReady = false
            play()
        } else if status == .loading {
            setStatus(.paused)
        }
    }

    private func timeControlStatusChanged(_ value: AVPlayer.TimeControlStatus) {
        guard currentItem != nil, currentAVItem != nil else { return }
        switch value {
        case .playing: setStatus(.playing)
        case .waitingToPlayAtSpecifiedRate: setStatus(.loading)
        case .paused: if status == .playing { setStatus(.paused) }
        @unknown default: break
        }
    }

    private func itemDidPlayToEnd(_ finished: ObjectIdentifier?) {
        guard let currentItem, let currentAVItem, finished == ObjectIdentifier(currentAVItem) else { return }
        release(currentAVItem)
        if let next = preparedNext, let nextAVItem {
            // AVQueuePlayer has already moved into the pre-rolled item: no gap, no reload.
            self.currentItem = next
            self.currentAVItem = nextAVItem
            let stream = streamInfo[ObjectIdentifier(nextAVItem)]
            timeOffset = stream?.startTime ?? 0
            currentIsLive = stream?.isLive ?? false
            self.nextAVItem = nil
            preparedNext = nil
            emit(.advanced(from: currentItem.ref, to: next.ref))
            emit(.time(next.ref, 0))
        } else {
            self.currentAVItem = nil
            // With nothing left, the queue player would otherwise sit "waiting to play".
            player.pause()
            setStatus(.paused)
            emit(.finished(currentItem.ref))
        }
    }

    private func emitTime(_ seconds: Double) {
        guard let currentItem, currentAVItem != nil, seconds.isFinite, pendingSeek == nil else { return }
        emit(.time(currentItem.ref, max(0, timeOffset + seconds)))
    }

    private func fail(_ ref: MediaRef, _ message: String) {
        setStatus(.failed(message))
        emit(.failed(ref, message))
    }

    private func setStatus(_ newStatus: PlaybackStatus) {
        guard status != newStatus else { return }
        status = newStatus
        emit(.status(newStatus))
    }

    private func emit(_ event: PlaybackEvent) {
        eventHandler?(event)
    }
}
