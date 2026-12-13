import Foundation

/// Throttles position writes into the store (and, for spoken audio, the sync outbox).
///
/// Periodic time updates are written at most once per `interval` per item; pauses, seeks,
/// item changes, completion and backgrounding force a write. Writes are chained so they reach
/// the repository in the order they were recorded.
@MainActor
final class ProgressReporter {
    private let repository: any ListeningStateRepository
    private let interval: TimeInterval
    private let now: () -> Date
    private var lastWrite: [MediaRef: Date] = [:]
    private var lastPosition: [MediaRef: TimeInterval] = [:]
    private var tail: Task<Void, Never>?

    init(
        repository: any ListeningStateRepository,
        interval: TimeInterval = 10,
        now: @escaping () -> Date = Date.init
    ) {
        self.repository = repository
        self.interval = interval
        self.now = now
    }

    func record(_ ref: MediaRef, position: TimeInterval, duration: TimeInterval, force: Bool) {
        let date = now()
        if !force, let last = lastWrite[ref], date.timeIntervalSince(last) < interval { return }
        if lastPosition[ref] == position, let last = lastWrite[ref], date.timeIntervalSince(last) < interval { return }
        lastWrite[ref] = date
        lastPosition[ref] = position

        let isFinished = duration > 0 && position >= duration
        // Music positions are device-local; only spoken audio is synced to the server.
        let sync = ref.kind.isSpokenAudio
        let repository = repository
        let previous = tail
        tail = Task {
            await previous?.value
            try? await repository.saveProgress(ref, position: position, isFinished: isFinished, sync: sync)
        }
    }

    /// Waits for every recorded write to reach the repository.
    func flush() async {
        await tail?.value
    }
}
