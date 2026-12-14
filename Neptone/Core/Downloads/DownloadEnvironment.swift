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
