import Foundation
import Observation

/// The listening state the screens observe: what is playing, the queue, history and positions.
///
/// It owns queue policy and delegates sound to a `PlaybackEngine`. Catalog data comes from the
/// `LibraryModel` (repositories); positions are saved through `ProgressReporter`.
@MainActor
@Observable
final class ListeningSession {
    let libraryModel: LibraryModel
    let neptuneUnavailable: Bool
    private(set) var currentItem: MediaItem?
    private(set) var isPlaying = false
    private(set) var queue: [MediaItem] = []
    private(set) var playbackRate: Float = 1
    private(set) var sleepTimer: SleepTimer?
    /// Listening time left on a `.minutes` sleep timer.
    private(set) var sleepRemaining: TimeInterval?
    @ObservationIgnored private var sleepChapterEnd: TimeInterval?
    /// Live position of `currentItem`, updated from engine events.
    private(set) var currentPosition: TimeInterval = 0

    @ObservationIgnored private var history: [MediaItem] = []
    @ObservationIgnored private var restrictedQueueKind: MediaKind?
    /// The playback queue is Up Next (synced) rather than a list played through locally.
    @ObservationIgnored private var queueFollowsUpNext = false
    @ObservationIgnored private let engine: any PlaybackEngine
    @ObservationIgnored private let sources: any PlayableSourceResolver
    @ObservationIgnored private let reporter: ProgressReporter
    @ObservationIgnored private let listening: any ListeningStateRepository
    @ObservationIgnored private let showPlayer: () -> Void
    @ObservationIgnored private var loadGeneration = 0
    /// For a multi-track book: the file the engine is playing. Positions stay on the book's
    /// timeline; engine times are offsets into this track.
    @ObservationIgnored private var trackIndex: Int?
    /// Lock screen, remote commands and interruptions. Attached by the app; nil in tests.
    @ObservationIgnored var systemIntegration: SystemPlaybackIntegration? {
        didSet { publishNowPlaying() }
    }

    init(
        dependencies: AppDependencies,
        libraryModel: LibraryModel? = nil,
        engine: (any PlaybackEngine)? = nil,
        reporter: ProgressReporter? = nil,
        showPlayer: @escaping () -> Void = {}
    ) {
        let model = libraryModel ?? LibraryModel(dependencies: dependencies)
        self.libraryModel = model
        self.engine = engine ?? dependencies.makePlaybackEngine()
        sources = dependencies.sources
        listening = dependencies.listening
        neptuneUnavailable = dependencies.neptuneUnavailable
        self.reporter = reporter ?? ProgressReporter(repository: dependencies.listening)
        self.showPlayer = showPlayer
        self.engine.eventHandler = { [weak self] event in self?.handle(event) }
        model.onUpNextChange = { [weak self] ids in self?.applyUpNext(ids) }
    }

    // MARK: Library passthrough

    var library: [MediaItem] { libraryModel.items }
    var playlists: [MusicPlaylist] { libraryModel.playlists }
    var recentChannels: [String] { libraryModel.recentChannels }
    var isLibraryEmpty: Bool { library.isEmpty }
    var hasLoadedLibrary: Bool { libraryModel.hasLoaded }

    var audiobookToResume: MediaItem? {
        libraryModel.recentAudiobookIDs
            .compactMap { id in library.first { $0.kind == .audiobooks && $0.id == id } }
            .first { position(for: $0) < $0.duration }
    }

    // MARK: Positions

    var position: TimeInterval {
        currentItem == nil ? 0 : currentPosition
    }

    var currentChapter: Chapter? {
        guard let currentItem else { return nil }
        return chapter(for: currentItem)
    }

    func chapter(for item: MediaItem) -> Chapter? {
        item.chapters.last { $0.start <= position(for: item) }
    }

    func progress(for item: MediaItem) -> Double {
        guard item.duration > 0 else { return 0 }
        return position(for: item) / item.duration
    }

    func position(for item: MediaItem) -> TimeInterval {
        if item.id == currentItem?.id { return currentPosition }
        return libraryModel.progress[item.ref]?.position ?? 0
    }

    // MARK: Starting playback

    func play(_ item: MediaItem, queue upcomingItems: [MediaItem]? = nil, queueKind: MediaKind? = nil) {
        startPlayback(item, queue: upcomingItems, queueKind: queueKind)
        showPlayer()
    }

    func playSong(_ item: MediaItem, queue upcomingItems: [MediaItem], queueKind: MediaKind? = nil) {
        guard item.kind == .music else { return }
        startPlayback(item, queue: upcomingItems, queueKind: queueKind)
    }

    private func startPlayback(_ item: MediaItem, queue upcomingItems: [MediaItem]?, queueKind: MediaKind?) {
        if item.kind == .podcasts {
            // A podcast episode plays on into Up Next (the server's episode queue), wherever
            // it was started from, and starting it takes it out of Up Next. With Up Next empty
            // it plays on through the list it was started from (kept on this device only).
            let upNext = item.ref.isPublicPodcast ? [] : upNextItems.filter { $0.id != item.id }
            restrictedQueueKind = .podcasts
            if !upNext.isEmpty || upcomingItems == nil {
                queueFollowsUpNext = true
                queue = upNext
            } else {
                queueFollowsUpNext = false
                var seen = Set([item.id])
                queue = (upcomingItems ?? []).filter { $0.kind == .podcasts && seen.insert($0.id).inserted }
            }
            if currentItem?.id != item.id { history.removeAll() }
            start(item, at: resumePosition(for: item))
            return
        }
        queueFollowsUpNext = false
        if let upcomingItems {
            restrictedQueueKind = queueKind
            var seen = Set([item.id])
            queue = upcomingItems.filter {
                (queueKind == nil || $0.kind == queueKind) && seen.insert($0.id).inserted
            }
        } else if let currentItem, currentItem.id != item.id {
            restrictedQueueKind = nil
            queue.removeAll()
        } else {
            removeFromQueue(item)
        }
        if upcomingItems != nil || currentItem?.id != item.id {
            history.removeAll()
        }

        start(item, at: resumePosition(for: item))
    }

    // MARK: Transport

    func togglePlayback() {
        guard let currentItem else {
            playNext()
            return
        }
        if isPlaying {
            pause()
        } else if currentPosition >= currentItem.duration || engine.currentItem?.ref != engineRef {
            start(currentItem, at: resumePosition(for: currentItem))
        } else {
            isPlaying = true
            engine.play()
            publishNowPlaying()
        }
    }

    func pause() {
        guard let currentItem, isPlaying else { return }
        isPlaying = false
        engine.pause()
        reporter.record(currentItem.ref, position: currentPosition, duration: currentItem.duration, force: true)
        publishNowPlaying()
    }

    func resume() {
        guard currentItem != nil, !isPlaying else { return }
        togglePlayback()
    }

    func seek(to time: TimeInterval) {
        guard let currentItem, time.isFinite else { return }
        currentPosition = min(max(0, time), currentItem.duration)
        libraryModel.applyLocalProgress(currentItem.ref, position: currentPosition, isFinished: false)
        if let (index, offset) = currentItem.trackPosition(at: currentPosition) {
            if index == trackIndex, engine.currentItem?.ref == engineRef {
                engine.seek(to: offset)
            } else {
                loadTrack(index, of: currentItem, at: offset)
            }
        } else {
            engine.seek(to: currentPosition)
        }
        reporter.record(currentItem.ref, position: currentPosition, duration: currentItem.duration, force: true)
        publishNowPlaying()
    }

    func skip(by interval: TimeInterval) {
        seek(to: position + interval)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = PlaybackRate.clamp(rate)
        engine.setRate(playbackRate)
        publishNowPlaying()
    }

    // MARK: Sleep timer

    func setSleepTimer(_ timer: SleepTimer?) {
        sleepTimer = timer
        sleepRemaining = nil
        sleepChapterEnd = nil
        switch timer {
        case .minutes(let minutes):
            sleepRemaining = TimeInterval(minutes * 60)
        case .endOfChapter:
            guard let currentItem else { break }
            sleepChapterEnd = currentItem.chapters.first { $0.start > currentPosition + 0.5 }?.start ?? currentItem.duration
        case .endOfItem, nil:
            break
        }
    }

    private func sleepTimerFired() {
        setSleepTimer(nil)
        pause()
    }

    /// Advances the sleep timer for playback that moved from `old` to `new`.
    private func advanceSleepTimer(from old: TimeInterval, to new: TimeInterval) {
        guard isPlaying, let timer = sleepTimer else { return }
        switch timer {
        case .minutes:
            let delta = new - old
            guard delta > 0, let remaining = sleepRemaining else { return }
            sleepRemaining = remaining - delta / Double(max(playbackRate, 0.1))
            if (sleepRemaining ?? 0) <= 0 { sleepTimerFired() }
        case .endOfChapter:
            guard let end = sleepChapterEnd, new >= end else { return }
            sleepTimerFired()
            seek(to: end)
        case .endOfItem:
            break
        }
    }

    func playNext() {
        guard let next = queue.first else { return }
        playQueued(next)
    }

    func playPrevious() {
        guard let previous = history.popLast() else {
            seek(to: 0)
            return
        }
        if let currentItem {
            removeFromQueue(currentItem)
            queue.insert(currentItem, at: 0)
        }
        start(previous, at: 0)
    }

    func playQueued(_ item: MediaItem) {
        guard queue.contains(where: { $0.id == item.id }) else { return }
        removeFromQueue(item)
        if let currentItem {
            history.append(currentItem)
        }
        start(item, at: item.kind == .audiobooks ? resumePosition(for: item) : 0)
    }

    // MARK: Chapters

    func selectChapter(_ chapter: Chapter) {
        guard currentItem?.chapters.contains(chapter) == true else { return }
        seek(to: chapter.start)
    }

    func skipToNextChapter() {
        guard let currentItem,
              let next = currentItem.chapters.first(where: { $0.start > currentPosition + 0.5 }) else { return }
        seek(to: next.start)
    }

    /// Restarts the current chapter, or goes to the previous one within its first 3 seconds.
    func skipToPreviousChapter() {
        guard let currentItem, let chapter = currentChapter,
              let index = currentItem.chapters.firstIndex(of: chapter) else { return }
        if currentPosition - chapter.start < 3, index > 0 {
            seek(to: currentItem.chapters[index - 1].start)
        } else {
            seek(to: chapter.start)
        }
    }

    // MARK: Queue

    func canEnqueue(_ item: MediaItem) -> Bool {
        allowsQueueing(item) && !queue.contains { $0.id == item.id }
    }

    func enqueue(_ item: MediaItem) {
        guard canEnqueue(item) else { return }
        queue.append(item)
        queueDidChange()
    }

    /// Marks a book or episode finished (it leaves Continue Listening on every device: the
    /// contract removes items from it only by completing them).
    func markFinished(_ item: MediaItem) {
        guard item.kind.isSpokenAudio else { return }
        if currentItem?.id == item.id { pause() }
        libraryModel.applyLocalProgress(item.ref, position: item.duration, isFinished: true)
        reporter.record(item.ref, position: item.duration, duration: item.duration, force: true)
        if item.kind == .podcasts { libraryModel.setPlayed(item, true) }
    }

    func isInProgress(_ item: MediaItem) -> Bool {
        let progress = libraryModel.progress[item.ref]
        return progress?.isFinished != true && position(for: item) > 0 && position(for: item) < item.duration
    }

    // MARK: Up Next (podcasts)

    /// Up Next's episodes that are in the library, in order.
    var upNextItems: [MediaItem] {
        let episodes = Dictionary(library.filter { $0.kind == .podcasts }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return libraryModel.upNextIDs.compactMap { episodes[$0] }
    }

    /// Whether the playback queue is Up Next right now (a podcast is playing, or only
    /// episodes are queued).
    private var queueIsUpNext: Bool {
        guard queueFollowsUpNext else { return false }
        if let currentItem { return currentItem.kind == .podcasts && !currentItem.ref.isPublicPodcast }
        return !queue.isEmpty && queue.allSatisfy { $0.kind == .podcasts }
    }

    func isInUpNext(_ item: MediaItem) -> Bool {
        libraryModel.upNextIDs.contains(item.id)
    }

    /// Play Next / Add to Queue for an episode: it goes into Up Next, which is the playback
    /// queue while a podcast plays (and waits there while music or a book plays).
    func queueEpisode(_ item: MediaItem, next: Bool) {
        guard item.kind == .podcasts, currentItem?.id != item.id else { return }
        var ids = libraryModel.upNextIDs.filter { $0 != item.id }
        if next { ids.insert(item.id, at: 0) } else { ids.append(item.id) }
        setUpNext(ids)
    }

    func removeFromUpNext(_ item: MediaItem) {
        setUpNext(libraryModel.upNextIDs.filter { $0 != item.id })
    }

    /// Reorders Up Next (`List.onMove` semantics over `upNextItems`).
    func moveUpNext(from source: IndexSet, to destination: Int) {
        var items = upNextItems
        items.move(fromOffsets: source, toOffset: destination)
        let known = Set(items.map(\.id))
        // Episodes not in the library (yet) keep their place at the end.
        setUpNext(items.map(\.id) + libraryModel.upNextIDs.filter { !known.contains($0) })
    }

    private func setUpNext(_ ids: [Episode.ID]) {
        libraryModel.saveUpNext(ids)
        if queueIsUpNext || currentItem?.kind == .podcasts || (currentItem == nil && queue.isEmpty) {
            queueFollowsUpNext = true
            restrictedQueueKind = .podcasts
            queue = upNextItems.filter { $0.id != currentItem?.id }
            queueDidChange()
        }
    }

    /// Another device's Up Next arrived: while it's the playback queue, follow it.
    private func applyUpNext(_ ids: [Episode.ID]) {
        guard queueIsUpNext else { return }
        let desired = upNextItems.filter { $0.id != currentItem?.id }
        guard desired.map(\.id) != queue.map(\.id) else { return }
        queue = desired
        queueDidChange()
    }

    // MARK: Music queue

    /// Reorders the playback queue (`List.onMove` semantics).
    func moveQueue(from source: IndexSet, to destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
        queueDidChange()
    }

    func removeFromQueue(at offsets: IndexSet) {
        queue.remove(atOffsets: offsets)
        queueDidChange()
    }

    func canQueueSong(_ item: MediaItem) -> Bool {
        item.kind == .music && allowsQueueing(item)
    }

    func queueSong(_ item: MediaItem, next: Bool) {
        guard canQueueSong(item) else { return }
        removeFromQueue(item)
        if next {
            queue.insert(item, at: 0)
        } else {
            queue.append(item)
        }
        queueDidChange()
    }

    func add(_ item: MediaItem, toPlaylist id: String) {
        libraryModel.add(item, toPlaylist: id)
    }

    func removeFromQueue(_ item: MediaItem) {
        let count = queue.count
        queue.removeAll { $0.id == item.id }
        if queue.count != count { queueDidChange() }
    }

    var hasUnsavedPositions: Bool { !reporter.unsaved.isEmpty }

    func retryPositions() {
        checkpoint()
        reporter.retryFailed()
    }

    /// Persists the current position, e.g. when the app moves to the background.
    func checkpoint() {
        guard let currentItem else { return }
        reporter.record(currentItem.ref, position: currentPosition, duration: currentItem.duration, force: true)
    }

    // MARK: Engine events

    private func handle(_ event: PlaybackEvent) {
        defer {
            if case .time = event {} else { publishNowPlaying() }
        }
        switch event {
        case .time(let ref, let time):
            guard let currentItem, ref == engineRef else { return }
            let previous = currentPosition
            currentPosition = min(bookTime(time), currentItem.duration)
            advanceSleepTimer(from: previous, to: currentPosition)
            reporter.record(currentItem.ref, position: currentPosition, duration: currentItem.duration, force: false)
        case .status(let status):
            switch status {
            case .playing: isPlaying = true
            case .paused, .idle, .failed: isPlaying = false
            case .loading: break
            }
        case .finished(let ref):
            guard let currentItem, ref == engineRef else { return }
            if let index = trackIndex, index + 1 < currentItem.tracks.count {
                // The next file wasn't prepared in time: continue there (not gapless).
                loadTrack(index + 1, of: currentItem, at: 0)
                return
            }
            finish(currentItem)
            if sleepTimer == .endOfItem {
                setSleepTimer(nil)
                isPlaying = false
            } else if queue.isEmpty {
                isPlaying = false
            } else {
                playNext()
            }
        case .advanced(let from, let to):
            if let currentItem, let index = trackIndex, from == engineRef {
                // Gapless hand-off to the book's next file: same book, same position.
                guard index + 1 < currentItem.tracks.count, to.id == currentItem.tracks[index + 1].id else { return }
                trackIndex = index + 1
                currentPosition = currentItem.tracks[index + 1].start
                prepareGaplessNext()
                return
            }
            guard let currentItem, from == currentItem.ref, let next = queue.first, next.ref == to else { return }
            finish(currentItem)
            queue.removeFirst()
            history.append(currentItem)
            self.currentItem = next
            currentPosition = 0
            libraryModel.noteListened(to: next)
            prepareGaplessNext()
            queueDidChange()
            if sleepTimer == .endOfItem { sleepTimerFired() }
            if sleepTimer == .endOfChapter { setSleepTimer(nil) }
        case .failed(let ref, _):
            guard ref == engineRef else { return }
            isPlaying = false
        }
    }

    private func finish(_ item: MediaItem) {
        currentPosition = item.duration
        libraryModel.applyLocalProgress(item.ref, position: item.duration, isFinished: true)
        reporter.record(item.ref, position: item.duration, duration: item.duration, force: true)
    }

    // MARK: Helpers

    private func allowsQueueing(_ item: MediaItem) -> Bool {
        (restrictedQueueKind == nil || restrictedQueueKind == item.kind) && currentItem?.id != item.id
    }

    private func resumePosition(for item: MediaItem) -> TimeInterval {
        let saved = position(for: item)
        return saved < item.duration || (item.ref.isPublicPodcast && item.duration == 0) ? saved : 0
    }

    private func start(_ item: MediaItem, at time: TimeInterval) {
        if sleepTimer == .endOfChapter, currentItem?.id != item.id { setSleepTimer(nil) }
        if let previous = currentItem, previous.id != item.id {
            reporter.record(previous.ref, position: currentPosition, duration: previous.duration, force: true)
        }
        currentItem = item
        currentPosition = time
        trackIndex = nil
        isPlaying = true
        libraryModel.applyLocalProgress(item.ref, position: time, isFinished: false)
        libraryModel.noteListened(to: item)
        reporter.record(item.ref, position: time, duration: item.duration, force: true)
        queueDidChange()
        publishNowPlaying()

        if let (index, offset) = item.trackPosition(at: time) {
            loadTrack(index, of: item, at: offset)
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        let sources = sources
        Task {
            let source: PlayableSource
            let resolved = await sources.source(for: item.ref)
            if case .encryptedFile = resolved {
                source = resolved
            } else if let url = item.publicAudioURL {
                source = .publicPodcast(url)
            } else {
                source = resolved
            }
            // A newer start() superseded this one while the source was resolving.
            guard generation == self.loadGeneration, self.currentItem?.id == item.id else { return }
            self.engine.setRate(self.playbackRate)
            self.engine.load(self.playbackItem(for: item, source: source), at: self.currentPosition, autoplay: self.isPlaying)
            self.prepareGaplessNext()
        }
    }

    // MARK: Multi-track books

    /// What the engine should be playing for `currentItem`: a book's current file, or the item.
    private var engineRef: MediaRef? {
        guard let currentItem else { return nil }
        if let trackIndex, currentItem.isMultiTrack, currentItem.tracks.indices.contains(trackIndex) {
            return MediaRef(currentItem.kind, currentItem.tracks[trackIndex].id)
        }
        return currentItem.ref
    }

    /// An engine time (an offset into the current file) on the book's timeline.
    private func bookTime(_ time: TimeInterval) -> TimeInterval {
        guard let currentItem, let trackIndex, currentItem.isMultiTrack else { return time }
        return currentItem.tracks[trackIndex].start + time
    }

    private func loadTrack(_ index: Int, of item: MediaItem, at offset: TimeInterval) {
        trackIndex = index
        loadGeneration += 1
        let generation = loadGeneration
        let sources = sources
        let ref = MediaRef(item.kind, item.tracks[index].id)
        Task {
            let source = await sources.source(for: ref)
            guard generation == self.loadGeneration, self.currentItem?.id == item.id, self.trackIndex == index else { return }
            self.engine.setRate(self.playbackRate)
            self.engine.load(self.trackItem(index, of: item, source: source), at: offset, autoplay: self.isPlaying)
            self.prepareGaplessNext()
        }
    }

    private func trackItem(_ index: Int, of item: MediaItem, source: PlayableSource) -> PlaybackItem {
        let track = item.tracks[index]
        return PlaybackItem(
            ref: MediaRef(item.kind, track.id),
            source: source,
            duration: track.duration,
            title: item.title,
            artist: item.creator,
            album: item.collectionTitle,
            artwork: item.artwork
        )
    }

    /// Only consecutive songs are handed to the engine for gapless transitions; spoken audio
    /// always restarts through `start` so it can resume from its saved position.
    private func prepareGaplessNext() {
        if let currentItem, let index = trackIndex, currentItem.isMultiTrack {
            // A book's files follow each other without a gap; nothing follows the last one.
            guard index + 1 < currentItem.tracks.count else {
                engine.prepareNext(nil)
                return
            }
            let generation = loadGeneration
            let sources = sources
            let ref = MediaRef(currentItem.kind, currentItem.tracks[index + 1].id)
            Task {
                let source = await sources.source(for: ref)
                guard generation == self.loadGeneration, self.currentItem?.id == currentItem.id, self.trackIndex == index else { return }
                self.engine.prepareNext(self.trackItem(index + 1, of: currentItem, source: source))
            }
            return
        }
        guard let currentItem, currentItem.kind == .music, let next = queue.first, next.kind == .music else {
            engine.prepareNext(nil)
            return
        }
        let generation = loadGeneration
        let sources = sources
        Task {
            let source = await sources.source(for: next.ref)
            guard generation == self.loadGeneration, self.queue.first?.id == next.id else { return }
            self.engine.prepareNext(self.playbackItem(for: next, source: source))
        }
    }

    private func queueDidChange() {
        if engine.currentItem?.ref == engineRef, trackIndex == nil {
            prepareGaplessNext()
        }
        let refs = queue.map(\.ref)
        let listening = listening
        Task { try? await listening.saveQueue(refs) }
        syncServerQueue()
    }

    /// Up Next while a podcast plays; the music queue (`PUT /me/music-queue`) while music
    /// plays. Each is sent only when its items changed.
    private func syncServerQueue() {
        if queueIsUpNext {
            let ids = queue.filter { $0.kind == .podcasts }.map(\.id)
            libraryModel.saveUpNext(ids)
        } else if let currentItem, currentItem.kind == .music {
            let ids = [currentItem.id] + queue.filter { $0.kind == .music }.map(\.id)
            let position = currentPosition
            let listening = listening
            Task { try? await listening.saveMusicQueue(ids, currentIndex: 0, position: position) }
        }
    }

    private func publishNowPlaying() {
        systemIntegration?.update(nowPlaying)
    }

    /// What the lock screen shows: always the item (a book, never one of its files), with
    /// the position and duration on the item's timeline.
    var nowPlaying: NowPlayingSnapshot? {
        guard let item = currentItem else { return nil }
        return NowPlayingSnapshot(
            title: item.title,
            artist: item.creator.isEmpty ? item.subtitle : item.creator,
            album: item.collectionTitle,
            chapter: currentChapter?.title,
            artwork: item.artwork,
            duration: item.duration,
            position: currentPosition,
            rate: playbackRate,
            isPlaying: isPlaying,
            isSpokenAudio: item.kind.isSpokenAudio,
            canGoNext: !queue.isEmpty || (item.kind == .audiobooks && !item.chapters.isEmpty)
        )
    }

    private func playbackItem(for item: MediaItem, source: PlayableSource) -> PlaybackItem {
        PlaybackItem(
            ref: item.ref,
            source: source,
            duration: item.duration,
            title: item.title,
            artist: item.creator,
            album: item.collectionTitle,
            artwork: item.artwork
        )
    }
}
