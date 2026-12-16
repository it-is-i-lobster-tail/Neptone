import Foundation

/// Where the bytes for one playable item come from.
enum PlayableSource: Hashable, Sendable {
    /// A plain file on disk (fixtures, imported files).
    case localFile(URL)
    /// Audio served directly by a public podcast publisher.
    case publicPodcast(URL)
    /// Bytes fetched on demand from the server through the injected `MediaDataProvider`.
    /// The player never receives a network URL: every read goes through the resource loader.
    case remote(MediaRef, profile: AudioProfile)
    /// A download encrypted at rest; decrypted chunk by chunk through the resource loader.
    case encryptedFile(URL)
    /// Nothing can play it right now (e.g. streaming on cellular is off); says why.
    case unavailable(String)
}

/// A server stream for AVPlayer: a seekable URL (an authorized loopback URL of the
/// transport), or a live transcode read through the resource loader.
struct RemoteStream: Sendable {
    var url: URL
    /// A live transcode: no byte ranges, so seeking outside what has arrived reopens the
    /// stream at the new time (`?t=`).
    var isLive: Bool
    /// The source time of the stream's first sample (live streams opened with `t`).
    var startTime: TimeInterval
    /// For live streams: the bytes as they arrive. AVPlayer refuses HTTP without byte ranges
    /// ("server not correctly configured", -12939), so it reads them through the loader.
    var liveSource: (any ByteSource)? = nil
}

/// Opens server streams for `.remote` sources. Originals and cached transcodes are plain
/// seekable HTTP (byte ranges); uncached transcodes are live and start at a time.
protocol RemoteStreamOpening: Sendable {
    func open(_ ref: MediaRef, profile: AudioProfile, at start: TimeInterval) async throws -> RemoteStream
}

/// Everything the engine needs to play one item.
struct PlaybackItem: Hashable, Sendable {
    var ref: MediaRef
    var source: PlayableSource
    /// Catalog duration, used until the asset reports its own.
    var duration: TimeInterval
    var title: String
    var artist: String
    var album: String?
    var artwork: ArtworkRef?

    var isSpokenAudio: Bool { ref.kind.isSpokenAudio }
}

enum PlaybackStatus: Hashable, Sendable {
    case idle
    case loading
    case playing
    case paused
    case failed(String)
}

enum PlaybackEvent: Hashable, Sendable {
    /// Periodic and post-seek position updates for the current item.
    case time(MediaRef, TimeInterval)
    case status(PlaybackStatus)
    /// The current item played to its end and nothing was prepared after it.
    case finished(MediaRef)
    /// The current item ended and the engine moved straight into the prepared next item
    /// without a gap.
    case advanced(from: MediaRef, to: MediaRef)
    case failed(MediaRef, String)
}

/// The seam between the listening session (queue, history, progress) and audio output.
///
/// Implementations:
/// * `AVPlaybackEngine` — `AVQueuePlayer`, background audio, resource-loader sources.
/// * `SimulatedPlaybackEngine` — a clock that advances through catalog durations, used for
///   `-useMockData` (the demo catalog has no audio) and for deterministic tests.
@MainActor
protocol PlaybackEngine: AnyObject {
    var status: PlaybackStatus { get }
    var currentItem: PlaybackItem? { get }
    var currentTime: TimeInterval { get }
    var rate: Float { get }
    /// Called on the main actor for every event, in order.
    var eventHandler: (@MainActor (PlaybackEvent) -> Void)? { get set }

    /// Replaces the current item and seeks to `time`. Plays once ready if `autoplay`.
    func load(_ item: PlaybackItem, at time: TimeInterval, autoplay: Bool)
    /// Preloads the item that should follow the current one for a gapless transition.
    /// Pass nil to clear. Only music is ever prepared; spoken audio resumes from saved positions.
    func prepareNext(_ item: PlaybackItem?)
    func play()
    func pause()
    func seek(to time: TimeInterval)
    /// Clamped to 0.5–3×. Spoken audio keeps its pitch.
    func setRate(_ rate: Float)
    func stop()
}

enum PlaybackRate {
    static let range: ClosedRange<Float> = 0.5...3
    static let presets: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    static func clamp(_ rate: Float) -> Float {
        min(max(rate, range.lowerBound), range.upperBound)
    }

    /// "1×", "1.25×", "0.5×".
    static func title(_ rate: Float) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}

/// When to stop playing on its own.
enum SleepTimer: Hashable, Sendable {
    /// After this many minutes of listening (paused time doesn't count).
    case minutes(Int)
    case endOfChapter
    case endOfItem

    static let minuteChoices = [5, 15, 30, 45, 60]

    var title: String {
        switch self {
        case .minutes(let minutes): "\(minutes) Minutes"
        case .endOfChapter: "End of Chapter"
        case .endOfItem: "End of Episode"
        }
    }
}

/// Supplies the source for a catalog item: a verified download when one may be played,
/// otherwise a remote stream.
protocol PlayableSourceResolver: Sendable {
    func source(for ref: MediaRef) async -> PlayableSource
}

struct RemoteSourceResolver: PlayableSourceResolver {
    var profile: AudioProfile = .original

    func source(for ref: MediaRef) async -> PlayableSource {
        .remote(ref, profile: profile)
    }
}
