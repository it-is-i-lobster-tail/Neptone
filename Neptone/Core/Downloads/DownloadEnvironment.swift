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
    /// The file was stored and its SHA-256 verified (server downloads: `confirm`).
    func confirm(_ ref: MediaRef, profile: AudioProfile, digest: String) async
    /// The listener removed the download (server downloads: `DELETE`).
    func release(_ ref: MediaRef) async

    // An item that is one file of a server download expanding to several (book, album,
    // playlist). The defaults ignore the group: a fetcher without server downloads fetches
    // every file on its own.
    func contentInfo(for ref: MediaRef, group: DownloadGroup?, profile: AudioProfile) async throws -> MediaContentInfo
    func bytes(for ref: MediaRef, group: DownloadGroup?, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error>
    func confirm(_ ref: MediaRef, group: DownloadGroup?, profile: AudioProfile, digest: String) async
    /// The whole group is no longer wanted (book removed, playlist snapshot replaced).
    func release(group: DownloadGroup) async
    /// Remove All: every listed item and group at once.
    func releaseAll(refs: [MediaRef], groups: [DownloadGroup]) async
}

extension DownloadFetcher {
    func confirm(_ ref: MediaRef, profile: AudioProfile, digest: String) async {}
    func release(_ ref: MediaRef) async {}

    func releaseAll(refs: [MediaRef], groups: [DownloadGroup]) async {
        for group in groups { await release(group: group) }
        for ref in refs { await release(ref) }
    }

    func contentInfo(for ref: MediaRef, group: DownloadGroup?, profile: AudioProfile) async throws -> MediaContentInfo {
        try await contentInfo(for: ref, profile: profile)
    }

    func bytes(for ref: MediaRef, group: DownloadGroup?, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error> {
        bytes(for: ref, profile: profile, from: offset, length: length)
    }

    func confirm(_ ref: MediaRef, group: DownloadGroup?, profile: AudioProfile, digest: String) async {
        await confirm(ref, profile: profile, digest: digest)
    }

    func release(group: DownloadGroup) async {}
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
    /// Cellular, personal hotspot, or Low Data Mode: anything a Wi-Fi-only kind waits out.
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

/// Time since boot (including sleep) and an identifier for the boot it belongs to. Readings
/// from the same boot can be subtracted to get real elapsed time no matter what the wall clock
/// says.
struct MonotonicReading: Hashable, Sendable, Codable {
    var bootID: String
    var uptime: TimeInterval
}

protocol MonotonicClock: Sendable {
    func reading() -> MonotonicReading?
}

struct SystemMonotonicClock: MonotonicClock {
    func reading() -> MonotonicReading? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let bootID = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard !bootID.isEmpty else { return nil }
        // CLOCK_MONOTONIC keeps counting while the device sleeps (unlike mach_absolute_time).
        return MonotonicReading(bootID: bootID, uptime: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000)
    }
}

final class ManualMonotonicClock: MonotonicClock {
    private let current: Mutex<MonotonicReading?>

    init(_ reading: MonotonicReading? = MonotonicReading(bootID: "boot-1", uptime: 1_000)) {
        current = Mutex(reading)
    }

    func reading() -> MonotonicReading? { current.withLock { $0 } }
    func advance(by seconds: TimeInterval) { current.withLock { $0?.uptime += seconds } }
    func reboot(_ bootID: String) { current.withLock { $0 = MonotonicReading(bootID: bootID, uptime: 10) } }
    func set(_ reading: MonotonicReading?) { current.withLock { $0 = reading } }
}

/// What the offline rule remembers between launches.
struct OfflineClockState: Hashable, Sendable, Codable {
    /// The server's clock at the last successful authenticated exchange.
    var serverTime: Date
    /// This device's wall clock at that moment.
    var wallAtContact: Date
    /// The latest (corrected) time observed locally since that contact. Reset to the server's
    /// time on every contact; only moves forward in between.
    var highWaterMark: Date
    /// Monotonic reading at the contact, for a floor on elapsed time within the same boot.
    var monotonicAtContact: MonotonicReading?
}

/// Downloads stay playable for 30 days after the last successful contact with the server.
///
/// Elapsed time is measured from the **server's** time at that contact, never the device's:
///
/// * A wall clock that is *behind* the server at contact is corrected by that skew, so winding
///   the clock back before a sync gains nothing.
/// * A wall clock that is *ahead* is not corrected: it only makes the window look shorter, so
///   winding the clock forward fails closed until the clock is right again and the server is
///   reached.
/// * Between contacts, "now" never goes earlier than the high-water mark of times already seen,
///   so winding the clock back after a sync gains nothing either.
/// * Within one boot, real elapsed time from the monotonic clock is a floor, catching rollbacks
///   that happen while the app isn't observing the clock.
struct OfflinePolicy: Sendable {
    static let window: TimeInterval = 30 * 24 * 60 * 60

    /// The wall clock corrected for a clock that was behind the server at the last contact.
    static func correctedNow(wallClock now: Date, state: OfflineClockState) -> Date {
        now + max(0, state.serverTime.timeIntervalSince(state.wallAtContact))
    }

    static func effectiveNow(wallClock now: Date, state: OfflineClockState) -> Date {
        max(correctedNow(wallClock: now, state: state), state.highWaterMark)
    }

    static func elapsed(state: OfflineClockState, wallClock now: Date, monotonic: MonotonicReading?) -> TimeInterval {
        var elapsed = effectiveNow(wallClock: now, state: state).timeIntervalSince(state.serverTime)
        if let monotonic, let start = state.monotonicAtContact, monotonic.bootID == start.bootID {
            elapsed = max(elapsed, monotonic.uptime - start.uptime)
        }
        return max(0, elapsed)
    }

    static func availability(state: OfflineClockState?, wallClock now: Date, monotonic: MonotonicReading?) -> OfflineAvailability {
        guard let state else { return .lockedUntilReconnect }
        let elapsed = elapsed(state: state, wallClock: now, monotonic: monotonic)
        guard elapsed < window else { return .lockedUntilReconnect }
        return .available(daysRemaining: max(1, Int(((window - elapsed) / 86_400).rounded(.up))))
    }

    /// The state after a successful exchange with the server.
    static func contact(serverTime: Date, wallClock now: Date, monotonic: MonotonicReading?) -> OfflineClockState {
        OfflineClockState(serverTime: serverTime, wallAtContact: now, highWaterMark: serverTime, monotonicAtContact: monotonic)
    }

    /// Ratchets the high-water mark with a local observation of the clock.
    static func observe(_ state: OfflineClockState, wallClock now: Date) -> OfflineClockState {
        var next = state
        next.highWaterMark = max(state.highWaterMark, correctedNow(wallClock: now, state: state))
        return next
    }
}
