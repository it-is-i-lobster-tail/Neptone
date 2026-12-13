import Foundation
import Synchronization

/// Fans a value out to any number of `AsyncStream` subscribers.
///
/// Repositories use it for their change feeds: a view model subscribes once and reloads
/// whenever a value arrives. Each subscriber keeps only the newest undelivered value, so a
/// slow consumer never builds up a backlog of stale notifications.
final class Broadcaster<Value: Sendable>: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<Value>.Continuation]>([:])

    init() {}

    func stream() -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.continuations.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }

    func send(_ value: Value) {
        let targets = continuations.withLock { Array($0.values) }
        for continuation in targets {
            continuation.yield(value)
        }
    }

    func finish() {
        let targets = continuations.withLock { storage in
            defer { storage.removeAll() }
            return Array(storage.values)
        }
        targets.forEach { $0.finish() }
    }
}

extension Broadcaster where Value == Void {
    func send() { send(()) }
}

/// Injectable wall clock. Tests substitute a manual clock to drive time-dependent policy.
protocol WallClock: Sendable {
    func now() -> Date
}

struct SystemWallClock: WallClock {
    func now() -> Date { Date() }
}

/// A clock whose time only moves when a test tells it to.
final class ManualWallClock: WallClock {
    private let current: Mutex<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        current = Mutex(start)
    }

    func now() -> Date { current.withLock { $0 } }

    func set(_ date: Date) { current.withLock { $0 = date } }

    func advance(by interval: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(interval) } }
}
