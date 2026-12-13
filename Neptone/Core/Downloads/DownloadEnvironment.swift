import Foundation
import Network
import Synchronization

// MARK: Fetching

/// Where download bytes come from. Resumable by byte offset: after an interruption the manager
/// asks again from the last durably written byte.
protocol DownloadFetcher: Sendable {
    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo
    /// Streams the content from `offset` to the end, in order.
    func bytes(for ref: MediaRef, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error>
}

/// Downloads through the same `MediaDataProvider` the player streams from, in fixed-size
/// range reads.
struct ProviderDownloadFetcher: DownloadFetcher {
    let provider: any MediaDataProvider
    var rangeSize: Int64 = 512 * 1_024

    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        try await provider.contentInfo(for: ref, profile: profile)
    }

    func bytes(for ref: MediaRef, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error> {
        let provider = provider
        let rangeSize = rangeSize
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var position = offset
                    while position < length {
                        try Task.checkCancellation()
                        let end = min(position + rangeSize, length)
                        let data = try await provider.read(ref, profile: profile, range: position..<end)
                        guard data.count == end - position else { throw MediaDataError.outOfRange }
                        continuation.yield(data)
                        position = end
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: Network

struct NetworkStatus: Hashable, Sendable {
    var isReachable: Bool
    /// Cellular, personal hotspot, or Low Data Mode: anything the Wi-Fi-only switch excludes.
    var isExpensive: Bool

    static let wifi = NetworkStatus(isReachable: true, isExpensive: false)
    static let cellular = NetworkStatus(isReachable: true, isExpensive: true)
    static let offline = NetworkStatus(isReachable: false, isExpensive: false)
}

protocol NetworkMonitoring: Sendable {
    func current() -> NetworkStatus
    func updates() -> AsyncStream<NetworkStatus>
}

final class SystemNetworkMonitor: NetworkMonitoring {
    private let monitor = NWPathMonitor()
    private let status = Mutex<NetworkStatus>(.wifi)
    private let broadcaster = Broadcaster<NetworkStatus>()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let value = NetworkStatus(isReachable: path.status == .satisfied,
                                      isExpensive: path.isExpensive || path.isConstrained)
            self?.status.withLock { $0 = value }
            self?.broadcaster.send(value)
        }
        monitor.start(queue: DispatchQueue(label: "com.brendonstanley.Neptone.network"))
    }

    deinit {
        monitor.cancel()
    }

    func current() -> NetworkStatus { status.withLock { $0 } }
    func updates() -> AsyncStream<NetworkStatus> { broadcaster.stream() }
}

final class ManualNetworkMonitor: NetworkMonitoring {
    private let status: Mutex<NetworkStatus>
    private let broadcaster = Broadcaster<NetworkStatus>()

    init(_ initial: NetworkStatus = .wifi) {
        status = Mutex(initial)
    }

    func set(_ value: NetworkStatus) {
        status.withLock { $0 = value }
        broadcaster.send(value)
    }

    func current() -> NetworkStatus { status.withLock { $0 } }
    func updates() -> AsyncStream<NetworkStatus> { broadcaster.stream() }
}

// MARK: Storage

protocol StorageInspecting: Sendable {
    /// Bytes the system will make available for important (user-requested) content.
    func availableBytes() -> Int64?
}

struct SystemStorageInspector: StorageInspecting {
    let directory: URL

    func availableBytes() -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

struct FixedStorageInspector: StorageInspecting {
    var bytes: Int64?
    func availableBytes() -> Int64? { bytes }
}

// MARK: Offline rule

/// Downloads stay playable for 30 days after the last successful contact with the server.
///
/// Setting the clock back must not extend that window, so the policy measures elapsed time
/// against a persisted high-water mark of the latest wall-clock time ever observed: "now" is
/// never earlier than a moment already seen. Setting the clock forward only shortens the
/// window, which is the safe direction.
struct OfflinePolicy: Sendable {
    static let window: TimeInterval = 30 * 24 * 60 * 60

    /// The time to measure with, never earlier than any time already observed.
    static func effectiveNow(wallClock now: Date, highWaterMark: Date?) -> Date {
        guard let highWaterMark else { return now }
        return max(now, highWaterMark)
    }

    static func availability(lastServerContact: Date?, highWaterMark: Date?, now: Date) -> OfflineAvailability {
        guard let lastServerContact else { return .lockedUntilReconnect }
        let effective = effectiveNow(wallClock: now, highWaterMark: highWaterMark)
        let elapsed = effective.timeIntervalSince(lastServerContact)
        guard elapsed < window else { return .lockedUntilReconnect }
        let remaining = window - max(0, elapsed)
        return .available(daysRemaining: max(1, Int((remaining / 86_400).rounded(.up))))
    }
}
