import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import Neptone

/// An in-memory `DownloadFetcher` with scripted faults.
final class FakeDownloadFetcher: DownloadFetcher {
    enum Fault: Sendable {
        /// Throw a transport error once `bytes` have been delivered.
        case failAfter(bytes: Int64)
        /// Deliver the content with one byte flipped.
        case corrupt
    }

    struct State {
        var faults: [Fault] = []
        var requestedOffsets: [Int64] = []
        var contentInfoCalls = 0
        var profiles: [AudioProfile] = []
    }

    let content: [MediaRef: Data]
    /// Different bytes per profile, where given (a transcode is a different file).
    let byProfile: [AudioProfile: [MediaRef: Data]]
    let contentType: String
    let chunk: Int
    let delay: Duration
    private let state = Mutex(State())

    init(content: [MediaRef: Data], byProfile: [AudioProfile: [MediaRef: Data]] = [:], chunk: Int = 16 * 1_024, delay: Duration = .zero, contentType: String = "public.mpeg-4-audio") {
        self.content = content
        self.byProfile = byProfile
        self.contentType = contentType
        self.chunk = chunk
        self.delay = delay
    }

    func script(_ faults: Fault...) { state.withLock { $0.faults.append(contentsOf: faults) } }
    var requestedOffsets: [Int64] { state.withLock { $0.requestedOffsets } }
    var profiles: [AudioProfile] { state.withLock { $0.profiles } }

    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        guard let data = byProfile[profile]?[ref] ?? content[ref] else { throw MediaDataError.notConnected }
        state.withLock {
            $0.contentInfoCalls += 1
            $0.profiles.append(profile)
        }
        return MediaContentInfo(length: Int64(data.count), contentType: contentType, digest: ContentDigest.sha256(data))
    }

    func bytes(for ref: MediaRef, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error> {
        let fault: Fault? = state.withLock { state in
            state.requestedOffsets.append(offset)
            return state.faults.isEmpty ? nil : state.faults.removeFirst()
        }
        var payload = byProfile[profile]?[ref] ?? content[ref] ?? Data()
        if case .corrupt = fault, !payload.isEmpty {
            payload[payload.count / 2] ^= 0xFF
        }
        let data = payload
        let chunk = chunk
        let delay = delay
        return AsyncThrowingStream { continuation in
            let task = Task {
                var position = Int(offset)
                while position < data.count {
                    if Task.isCancelled { break }
                    if case .failAfter(let limit) = fault, Int64(position) >= limit {
                        continuation.finish(throwing: MediaDataError.transport("connection reset"))
                        return
                    }
                    if delay > .zero { try? await Task.sleep(for: delay) }
                    let end = min(position + chunk, data.count)
                    continuation.yield(data.subdata(in: position..<end))
                    position = end
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

enum DownloadFixtures {
    static func bytes(_ count: Int, seed: UInt8 = 7) -> Data {
        var generator = SeededGenerator(seed: UInt64(seed))
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    static func request(_ ref: MediaRef, digest: String? = nil) -> DownloadRequest {
        DownloadRequest(ref: ref, title: ref.id, audioVersion: "v1", expectedDigest: digest)
    }

    static func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "downloads-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A download manager on an in-memory store and a temporary folder.
struct DownloadHarness {
    let database: AppDatabase
    let directory: URL
    let secrets = InMemorySecretStore()
    let network: ManualNetworkMonitor
    let clock = ManualWallClock()
    let monotonic = ManualMonotonicClock()
    let fetcher: FakeDownloadFetcher
    let manager: DownloadManager

    var keyring: DownloadKeyring { DownloadKeyring(secrets: secrets) }

    init(content: [MediaRef: Data], network: NetworkStatus = .wifi, storage: Int64? = 100 * 1_024 * 1_024 * 1_024,
         chunkDelay: Duration = .zero, database: AppDatabase? = nil, directory: URL? = nil,
         fetcher: FakeDownloadFetcher? = nil, secrets: InMemorySecretStore? = nil,
         serverFetcher: (any DownloadFetcher)? = nil) throws {
        self.database = try database ?? AppDatabase.inMemory()
        self.directory = directory ?? DownloadFixtures.temporaryDirectory()
        self.network = ManualNetworkMonitor(network)
        self.fetcher = fetcher ?? FakeDownloadFetcher(content: content, delay: chunkDelay)
        let store = secrets ?? self.secrets
        manager = DownloadManager(
            database: self.database, directory: self.directory, fetcher: serverFetcher ?? self.fetcher,
            keyring: DownloadKeyring(secrets: store), network: self.network,
            storage: FixedStorageInspector(bytes: storage), clock: clock, monotonic: monotonic, syncInterval: 16 * 1_024
        )
    }

    /// A successful server exchange at the server's `time` (defaults to the device clock).
    func contact(at time: Date? = nil) async {
        await manager.noteServerContact(serverTime: time ?? clock.now())
    }

    func record(_ ref: MediaRef) async -> DownloadRecord? {
        await manager.downloads().first { $0.ref == ref }
    }

    /// Polls until an async `condition` holds.
    func waitFor(timeout: Duration = .seconds(10), _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// Polls the manager until `condition` holds.
    func wait(timeout: Duration = .seconds(10), until condition: @escaping @Sendable ([DownloadRecord]) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(await manager.downloads()) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition(await manager.downloads())
    }

    func decrypted(_ ref: MediaRef) async throws -> Data {
        let record = try #require(await record(ref))
        let reader = try EncryptedFileReader(url: await manager.fileURL(record.fileName), keyring: keyring)
        return try reader.read(0..<reader.plaintextLength)
    }
}

