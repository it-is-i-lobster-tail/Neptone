import Foundation
import Observation

/// Throttles position writes into the store (and, for spoken audio, the sync outbox).
///
/// Periodic time updates are written at most once per `interval` per item; pauses, seeks,
/// item changes, completion and backgrounding force a write. Writes are chained so they reach
/// the repository in the order they were recorded.
@MainActor
@Observable
final class ProgressReporter {
    private let repository: any ListeningStateRepository
    private let interval: TimeInterval
    private let now: () -> Date
    private struct Checkpoint: Equatable {
        let position: TimeInterval
        let duration: TimeInterval
    }
    private var failed: [MediaRef: Checkpoint] = [:]
    var unsaved: Set<MediaRef> { Set(failed.keys) }
    @ObservationIgnored private var lastAttempt: [MediaRef: Date] = [:]
    @ObservationIgnored private var lastWrite: [MediaRef: Date] = [:]
    @ObservationIgnored private var lastSaved: [MediaRef: Checkpoint] = [:]
    @ObservationIgnored private var tail: Task<Void, Never>?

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
        let previous = tail
        tail = Task {
            await previous?.value
            let point = Checkpoint(position: position, duration: duration)
            // Throttle disk attempts, but keep the latest position for a
            // manual retry. A clock change must not suppress future writes.
            if !force, let last = lastAttempt[ref], date >= last, date.timeIntervalSince(last) < interval {
                if failed[ref] != nil { failed[ref] = point }
                return
            }
            if failed[ref] == nil, let last = lastWrite[ref], date >= last, date.timeIntervalSince(last) < interval,
               lastSaved[ref] == point { return }
            await save(ref, point, at: date)
        }
    }

    private func save(_ ref: MediaRef, _ point: Checkpoint, at date: Date) async {
        lastAttempt[ref] = date
        do {
            try await repository.saveProgress(ref, position: point.position,
                isFinished: point.duration > 0 && point.position >= point.duration, sync: ref.kind.isSpokenAudio && !ref.isPublicPodcast)
            lastWrite[ref] = date
            lastSaved[ref] = point
            if failed[ref] != nil { failed.removeValue(forKey: ref) }
        } catch {
            failed[ref] = point
        }
    }

    /// A manual retry must not send an older checkpoint over a newer one.
    /// Read the pending position only after earlier writes finish.
    func retryFailed() {
        let previous = tail
        tail = Task {
            await previous?.value
            for (ref, point) in failed {
                await save(ref, point, at: now())
            }
        }
    }

    /// Waits for every recorded write to reach the repository.
    func flush() async {
        await tail?.value
    }
}
