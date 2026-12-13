import AVFoundation
import Foundation
import Synchronization
@testable import Neptone

final class FixtureBundleToken {}

enum AudioFixtures {
    static func url(_ name: String) -> URL {
        Bundle(for: FixtureBundleToken.self).url(forResource: name, withExtension: "m4a")!
    }

    static var toneA: URL { url("tone-a") }
    static var toneB: URL { url("tone-b") }
}

/// An in-process `MediaDataProvider` serving bytes from bundled files, recording every read.
final class FakeMediaDataProvider: MediaDataProvider {
    private let files: [MediaRef: URL]
    private let reads = Mutex<[Range<Int64>]>([])
    private let infoRequests = Mutex(0)

    init(files: [MediaRef: URL]) {
        self.files = files
    }

    var recordedReads: [Range<Int64>] { reads.withLock { $0 } }
    var contentInfoRequests: Int { infoRequests.withLock { $0 } }

    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        infoRequests.withLock { $0 += 1 }
        guard let url = files[ref] else { throw MediaDataError.notConnected }
        var info = try await FileByteSource(url: url).contentInfo()
        info.digest = ContentDigest.sha256(try Data(contentsOf: url))
        return info
    }

    func read(_ ref: MediaRef, profile: AudioProfile, range: Range<Int64>) async throws -> Data {
        guard let url = files[ref] else { throw MediaDataError.notConnected }
        reads.withLock { $0.append(range) }
        return try await FileByteSource(url: url).read(range)
    }
}

@MainActor
final class NoAudioSession: AudioSessionControlling {
    private(set) var activations: [Bool] = []
    func activate(forSpokenAudio spoken: Bool) { activations.append(spoken) }
}

@MainActor
final class EventLog {
    private(set) var events: [PlaybackEvent] = []

    func attach(to engine: any PlaybackEngine) {
        engine.eventHandler = { [weak self] in self?.events.append($0) }
    }

    func lastTime(for ref: MediaRef) -> TimeInterval? {
        events.reversed().lazy.compactMap { event -> TimeInterval? in
            if case .time(let eventRef, let time) = event, eventRef == ref { return time }
            return nil
        }.first
    }

    func contains(_ event: PlaybackEvent) -> Bool { events.contains(event) }
}

/// Polls until `condition` holds or `timeout` elapses.
@MainActor
func waitUntil(timeout: Duration = .seconds(10), _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return condition()
}

extension PlaybackItem {
    static func fixture(_ ref: MediaRef, source: PlayableSource, duration: TimeInterval) -> PlaybackItem {
        PlaybackItem(ref: ref, source: source, duration: duration, title: ref.id, artist: "Tone", album: nil, artwork: nil)
    }
}
