@preconcurrency import AVFoundation
import MediaPlayer
import UIKit

// MARK: Audio session

@MainActor
protocol AudioSessionControlling: AnyObject {
    func activate(forSpokenAudio: Bool)
}

/// Configures `AVAudioSession` for background playback (`UIBackgroundModes` contains `audio`).
@MainActor
final class SystemAudioSession: AudioSessionControlling {
    private var configuredForSpokenAudio: Bool?

    nonisolated init() {}

    func activate(forSpokenAudio spoken: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if configuredForSpokenAudio != spoken {
                try session.setCategory(.playback, mode: spoken ? .spokenAudio : .default, policy: .longFormAudio)
                configuredForSpokenAudio = spoken
            }
            try session.setActive(true)
        } catch {
            // Playback still works in the foreground; nothing useful to surface to the listener.
        }
    }
}

/// Interruptions (calls, Siri, alarms) and route changes (headphones unplugged).
@MainActor
final class AudioInterruptionMonitor {
    enum Event: Equatable {
        case interruptionBegan
        case interruptionEnded(shouldResume: Bool)
        /// The output device went away; playback must pause (e.g. headphones unplugged).
        case outputDeviceLost
    }

    private var tokens: [any NSObjectProtocol] = []

    init(handler: @escaping @MainActor (Event) -> Void) {
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let event = Self.interruptionEvent(from: note.userInfo ?? [:])
            MainActor.assumeIsolated { if let event { handler(event) } }
        })
        tokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
            let event = Self.routeEvent(from: note.userInfo ?? [:])
            MainActor.assumeIsolated { if let event { handler(event) } }
        })
    }

    isolated deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
    }

    nonisolated static func interruptionEvent(from info: [AnyHashable: Any]) -> Event? {
        guard let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
        switch type {
        case .began:
            return .interruptionBegan
        case .ended:
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init) ?? []
            return .interruptionEnded(shouldResume: options.contains(.shouldResume))
        @unknown default:
            return nil
        }
    }

    nonisolated static func routeEvent(from info: [AnyHashable: Any]) -> Event? {
        guard let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return nil }
        return .outputDeviceLost
    }
}

// MARK: Now Playing and remote commands

/// What the lock screen, Control Center and accessories show.
struct NowPlayingSnapshot: Equatable {
    var title: String
    var artist: String
    var album: String?
    var chapter: String?
    var artwork: ArtworkRef?
    var duration: TimeInterval
    var position: TimeInterval
    var rate: Float
    var isPlaying: Bool
    var isSpokenAudio: Bool
    var canGoNext: Bool
}

/// Connects a `ListeningSession` to `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter` and
/// audio-session interruptions.
@MainActor
final class SystemPlaybackIntegration {
    static let skipBackwardInterval: TimeInterval = 15
    static let skipForwardInterval: TimeInterval = 30

    private weak var session: ListeningSession?
    private let artwork: any ArtworkResolver
    private var interruptions: AudioInterruptionMonitor?
    private var resumeAfterInterruption = false
    private var lastSnapshot: NowPlayingSnapshot?
    private var artworkCache: (ArtworkRef, MPMediaItemArtwork)?
    private var commandTargets: [(MPRemoteCommand, Any)] = []

    init(session: ListeningSession, artwork: any ArtworkResolver) {
        self.session = session
        self.artwork = artwork
        interruptions = AudioInterruptionMonitor { [weak self] event in self?.handle(event) }
        registerCommands()
    }

    func handle(_ event: AudioInterruptionMonitor.Event) {
        guard let session else { return }
        switch event {
        case .interruptionBegan:
            resumeAfterInterruption = session.isPlaying
            session.pause()
        case .interruptionEnded(let shouldResume):
            if shouldResume && resumeAfterInterruption { session.resume() }
            resumeAfterInterruption = false
        case .outputDeviceLost:
            session.pause()
        }
    }

    /// Pushes the session's state to the system, skipping no-op updates.
    func update(_ snapshot: NowPlayingSnapshot?) {
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        let center = MPNowPlayingInfoCenter.default()
        guard let snapshot else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: snapshot.title,
            MPMediaItemPropertyArtist: snapshot.artist,
            MPMediaItemPropertyPlaybackDuration: snapshot.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.position,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.isPlaying ? Double(snapshot.rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(snapshot.rate),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if let album = snapshot.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let chapter = snapshot.chapter { info[MPMediaItemPropertyAlbumTitle] = chapter }
        if let item = mediaArtwork(for: snapshot.artwork) { info[MPMediaItemPropertyArtwork] = item }
        center.nowPlayingInfo = info
        center.playbackState = snapshot.isPlaying ? .playing : .paused

        let commands = MPRemoteCommandCenter.shared()
        commands.skipForwardCommand.isEnabled = snapshot.isSpokenAudio
        commands.skipBackwardCommand.isEnabled = snapshot.isSpokenAudio
        commands.changePlaybackRateCommand.isEnabled = snapshot.isSpokenAudio
        commands.nextTrackCommand.isEnabled = snapshot.canGoNext
    }

    private func mediaArtwork(for ref: ArtworkRef?) -> MPMediaItemArtwork? {
        guard let ref else { return nil }
        if let cached = artworkCache, cached.0 == ref { return cached.1 }
        guard let name = artwork.bundledAssetName(for: ref), let image = UIImage(named: name) else { return nil }
        let item = Self.artwork(for: image)
        artworkCache = (ref, item)
        return item
    }

    /// MediaPlayer calls the request handler on its own queue, so it must not inherit this
    /// class's main-actor isolation (that traps at runtime).
    private nonisolated static func artwork(for image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    private func registerCommands() {
        let commands = MPRemoteCommandCenter.shared()
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForwardInterval)]
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBackwardInterval)]
        commands.changePlaybackRateCommand.supportedPlaybackRates = PlaybackRate.presets.map { NSNumber(value: $0) }

        on(commands.playCommand) { $0.resume(); return .success }
        on(commands.pauseCommand) { $0.pause(); return .success }
        on(commands.togglePlayPauseCommand) { $0.togglePlayback(); return .success }
        on(commands.nextTrackCommand) { session in
            if session.currentItem?.kind == .audiobooks, !(session.currentItem?.chapters.isEmpty ?? true) {
                session.skipToNextChapter()
            } else {
                session.playNext()
            }
            return .success
        }
        on(commands.previousTrackCommand) { session in
            if session.currentItem?.kind == .audiobooks, !(session.currentItem?.chapters.isEmpty ?? true) {
                session.skipToPreviousChapter()
            } else {
                session.playPrevious()
            }
            return .success
        }
        on(commands.skipForwardCommand) { $0.skip(by: Self.skipForwardInterval); return .success }
        on(commands.skipBackwardCommand) { $0.skip(by: -Self.skipBackwardInterval); return .success }
        onEvent(commands.changePlaybackPositionCommand) { session, event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            session.seek(to: event.positionTime)
            return .success
        }
        onEvent(commands.changePlaybackRateCommand) { session, event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            session.setPlaybackRate(event.playbackRate)
            return .success
        }
    }

    private func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (ListeningSession) -> MPRemoteCommandHandlerStatus) {
        onEvent(command) { session, _ in action(session) }
    }

    private func onEvent(
        _ command: MPRemoteCommand,
        _ action: @escaping @MainActor (ListeningSession, MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] event in
            // Remote command handlers are delivered on the main thread.
            MainActor.assumeIsolated {
                guard let session = self?.session else { return .noActionableNowPlayingItem }
                return action(session, event)
            }
        }
        commandTargets.append((command, target))
    }
}
