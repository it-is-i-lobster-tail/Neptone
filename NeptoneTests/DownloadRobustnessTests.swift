import CryptoKit
import Foundation
import GRDB
import Synchronization
import Testing
@testable import Neptone

@Suite("Download races")
struct DownloadRaceTests {
    let refs = (1...4).map { MediaRef(.podcasts, "ep_race_\($0)") }

    @Test func enqueueThenImmediatePauseIsNotStuck() async throws {
        let ref = refs[0]
        let harness = try DownloadHarness(content: [ref: DownloadFixtures.bytes(200_000)], chunkDelay: .milliseconds(2))
        for _ in 0..<20 {
            try await harness.manager.enqueue(DownloadFixtures.request(ref))
            await harness.manager.pause(ref)
            await harness.manager.waitUntilIdle()
            #expect(await harness.record(ref)?.state == .paused)
            await harness.manager.cancel(ref)
        }
    }

    @Test func enqueueThenWifiHoldIsNotStuck() async throws {
        let ref = refs[0]
        let harness = try DownloadHarness(content: [ref: DownloadFixtures.bytes(200_000)], chunkDelay: .milliseconds(2))
        try await harness.manager.enqueue(DownloadFixtures.request(ref))
        harness.network.set(.cellular)
        #expect(await harness.wait { $0.first?.state == .waitingForWiFi })
        try await Task.sleep(for: .milliseconds(50))
        #expect(await harness.record(ref)?.state == .waitingForWiFi)
    }

    @Test(arguments: [1, 2, 3, 4, 5])
    func randomInterleavingsNeverLeaveStuckStates(seed: UInt64) async throws {
        let content = Dictionary(uniqueKeysWithValues: refs.enumerated().map { ($1, DownloadFixtures.bytes(150_000 + $0 * 7_777, seed: UInt8($0))) })
        let harness = try DownloadHarness(content: content, chunkDelay: .milliseconds(1))
        var generator = SeededGenerator(seed: seed)
        for _ in 0..<150 {
            let ref = refs.randomElement(using: &generator)!
            switch Int.random(in: 0..<10, using: &generator) {
            case 0...3: try await harness.manager.enqueue(DownloadFixtures.request(ref))
            case 4...5: await harness.manager.pause(ref)
            case 6...7: await harness.manager.resume(ref)
            case 8: await harness.manager.cancel(ref)
            default: try await Task.sleep(for: .milliseconds(Int.random(in: 0...5, using: &generator)))
            }
            if Bool.random(using: &generator) { await Task.yield() }
        }
        await harness.manager.waitUntilIdle()
        for record in await harness.manager.downloads() {
            #expect([.completed, .paused, .failed].contains(record.state), "\(record.ref) stuck in \(record.state)")
        }

        // Everything left can still finish, and finishes intact.
        for record in await harness.manager.downloads() where record.state != .completed {
            await harness.manager.resume(record.ref)
        }
        #expect(await harness.wait { $0.allSatisfy { $0.state == .completed } })
        for record in await harness.manager.downloads() {
            #expect(try await harness.decrypted(record.ref) == content[record.ref])
        }
    }
}

@Suite("Encrypted file boundaries")
struct EncryptedFileBoundaryTests {
    static let chunk = 4_096
    static let sizes: [Int] = (0...3).flatMap { k in [k * chunk - 1, k * chunk, k * chunk + 1] }.filter { $0 >= 0 }

    enum Kill: CaseIterable { case afterFinish, beforeAnyData, oneShort, exactChunk, oneOver, allDataUnfinished }

    @Test(arguments: sizes, Kill.allCases)
    func resumeAfterKillAtAnyPoint(size: Int, kill: Kill) throws {
        let keyring = DownloadKeyring(secrets: InMemorySecretStore())
        let data = DownloadFixtures.bytes(size, seed: UInt8(size % 251))
        let url = DownloadFixtures.temporaryDirectory().appending(path: "f.npte")
        do {
            let writer = try EncryptedFileWriter.create(at: url, keyring: keyring, contentType: "public.mp3", chunkSize: Self.chunk)
            let written: Int = switch kill {
            case .afterFinish, .allDataUnfinished: size
            case .beforeAnyData: 0
            case .oneShort: min(size, max(0, Self.chunk - 1))
            case .exactChunk: min(size, Self.chunk)
            case .oneOver: min(size, Self.chunk + 1)
            }
            try writer.append(data.prefix(written))
            if kill == .afterFinish { try writer.finish() } else { try writer.synchronize() }
            // The process dies here: the writer is simply dropped.
        }

        let resumed = try EncryptedFileWriter.resume(at: url, keyring: keyring)
        if kill == .afterFinish {
            #expect(resumed.isFinalized, "a finished file must be recognised, size \(size)")
            #expect(resumed.durableLength == Int64(size))
            #expect(throws: EncryptedFileFormat.FormatError.alreadyFinalized) { try resumed.append(Data([1])) }
        } else {
            #expect(!resumed.isFinalized)
            #expect(resumed.durableLength % Int64(Self.chunk) == 0)
            try resumed.append(data.suffix(from: Int(resumed.durableLength)))
            try resumed.finish()
        }
        let reader = try EncryptedFileReader(url: url, keyring: keyring)
        #expect(reader.plaintextLength == Int64(size))
        #expect(try reader.read(0..<Int64(size)) == data)
        #expect(try reader.plaintextDigest() == ContentDigest.sha256(data))
    }

    @Test(arguments: [2 * 65_536, 2 * 65_536 + 1, 2 * 65_536 - 1])
    func killDuringVerifyGoesStraightToVerification(size: Int) async throws {
        let ref = MediaRef(.music, "tr_exact")
        let data = DownloadFixtures.bytes(size)
        let database = try AppDatabase.inMemory()
        let directory = DownloadFixtures.temporaryDirectory()
        let secrets = InMemorySecretStore()
        let first = try DownloadHarness(content: [ref: data], database: database, directory: directory, secrets: secrets)
        try await first.manager.enqueue(DownloadFixtures.request(ref))
        #expect(await first.wait { $0.first?.state == .completed })
        try await database.writer.write { db in try db.execute(sql: "UPDATE download SET state = 'verifying'") }

        let fetcher = FakeDownloadFetcher(content: [ref: data])
        let second = try DownloadHarness(content: [:], database: database, directory: directory, fetcher: fetcher, secrets: secrets)
        await second.manager.start()
        #expect(await second.wait { $0.first?.state == .completed })
        #expect(fetcher.requestedOffsets.isEmpty, "no bytes re-fetched, nothing appended")
        let record = try #require(await second.record(ref))
        let reader = try EncryptedFileReader(url: await second.manager.fileURL(record.fileName), keyring: DownloadKeyring(secrets: secrets))
        #expect(try reader.read(0..<reader.plaintextLength) == data)
    }
}

@Suite("Download keys and formats")
struct DownloadKeyTests {
    let ref = MediaRef(.audiobooks, "bk_key")

    @Test func readPathsNeverCreateTheMasterKey() throws {
        let secrets = InMemorySecretStore()
        let keyring = DownloadKeyring(secrets: secrets)
        #expect(throws: DownloadKeyring.KeyringError.missingMasterKey) { try keyring.unwrap(Data(count: 40)) }
        #expect(!keyring.hasMasterKey())
        #expect(try secrets.data(for: DownloadKeyring.masterKeyAccount) == nil)
    }

    @Test func lostMasterKeyMarksDownloadsForRedownload() async throws {
        let data = DownloadFixtures.bytes(80_000)
        let harness = try DownloadHarness(content: [ref: data])
        try await harness.manager.enqueue(DownloadFixtures.request(ref))
        #expect(await harness.wait { $0.first?.state == .completed })
        await harness.contact()
        let fileName = try #require(await harness.record(ref)?.fileName)

        try harness.secrets.set(nil, for: DownloadKeyring.masterKeyAccount)
        #expect(await harness.manager.playableFile(for: ref) == nil, "an unreadable file is never handed to the player")
        let record = try #require(await harness.record(ref))
        #expect(record.state == .failed)
        #expect(record.failureReason == DownloadManager.unreadableReason)
        #expect(!FileManager.default.fileExists(atPath: await harness.manager.fileURL(fileName).path))
        #expect(!harness.keyring.hasMasterKey(), "checking didn't silently create a new key")

        await harness.manager.resume(ref)
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(await harness.manager.playableFile(for: ref) != nil)
        #expect(try await harness.decrypted(ref) == data)
    }

    @Test func lostMasterKeyIsNoticedAtLaunch() async throws {
        let database = try AppDatabase.inMemory()
        let directory = DownloadFixtures.temporaryDirectory()
        let secrets = InMemorySecretStore()
        let first = try DownloadHarness(content: [ref: DownloadFixtures.bytes(30_000)], database: database, directory: directory, secrets: secrets)
        try await first.manager.enqueue(DownloadFixtures.request(ref))
        #expect(await first.wait { $0.first?.state == .completed })

        try secrets.set(nil, for: DownloadKeyring.masterKeyAccount)
        let second = try DownloadHarness(content: [:], database: database, directory: directory, secrets: secrets)
        await second.manager.start()
        #expect(await second.record(ref)?.state == .failed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func contentTypeIsValidatedAtWriteTime() throws {
        let keyring = DownloadKeyring(secrets: InMemorySecretStore())
        let url = DownloadFixtures.temporaryDirectory().appending(path: "x.npte")
        for bad in ["", "public.mp3\u{e9}", "with space", String(repeating: "a", count: 128), "tab\t"] {
            #expect(throws: EncryptedFileFormat.FormatError.invalidContentType) {
                try EncryptedFileWriter.create(at: url, keyring: keyring, contentType: bad)
            }
        }
        let longest = String(repeating: "a", count: 127)
        let writer = try EncryptedFileWriter.create(at: url, keyring: keyring, contentType: longest)
        try writer.finish()
        #expect(try EncryptedFileReader(url: url, keyring: keyring).header.contentType == longest)
    }

    @Test func serverSendingAnInvalidContentTypeFailsTheDownload() async throws {
        let fetcher = FakeDownloadFetcher(content: [ref: DownloadFixtures.bytes(10_000)], contentType: "audio/ünïcode")
        let harness = try DownloadHarness(content: [:], fetcher: fetcher)
        try await harness.manager.enqueue(DownloadFixtures.request(ref))
        #expect(await harness.wait { $0.first?.state == .failed })
        #expect(fetcher.requestedOffsets.isEmpty)
    }

    @Test func keychainUpdatesInPlace() throws {
        let store = KeychainSecretStore(service: "com.brendonstanley.Neptone.tests.\(UUID().uuidString)")
        defer { try? store.set(nil, for: "probe") }
        try store.set(Data([1]), for: "probe")
        try store.set(Data([2, 2]), for: "probe")
        #expect(try store.data(for: "probe") == Data([2, 2]))
        try store.set(nil, for: "probe")
        try store.set(nil, for: "probe")
        #expect(try store.data(for: "probe") == nil)
    }
}

/// Counts Keychain reads, to show the key is unwrapped once per source.
final class CountingSecretStore: SecretStore {
    let inner = InMemorySecretStore()
    private let reads = Mutex(0)
    var readCount: Int { reads.withLock { $0 } }

    func data(for account: String) throws -> Data? {
        reads.withLock { $0 += 1 }
        return try inner.data(for: account)
    }

    func set(_ data: Data?, for account: String) throws { try inner.set(data, for: account) }
}

@Suite("Encrypted byte source")
struct EncryptedByteSourceTests {
    @Test func sharesOneReaderAndKeepsUp() async throws {
        let secrets = CountingSecretStore()
        let keyring = DownloadKeyring(secrets: secrets)
        let size = 8 * 1_024 * 1_024
        let data = DownloadFixtures.bytes(size)
        let url = DownloadFixtures.temporaryDirectory().appending(path: "big.npte")
        let writer = try EncryptedFileWriter.create(at: url, keyring: keyring, contentType: "public.mp3")
        try writer.append(data)
        try writer.finish()

        let source = EncryptedFileByteSource(url: url, keyring: keyring)
        let readsBefore = secrets.readCount
        let start = ContinuousClock.now
        #expect(try await source.contentInfo().length == Int64(size))
        var offset = 0
        var collected = Data(capacity: size)
        while offset < size {
            let end = min(offset + 256 * 1_024, size)
            collected.append(try await source.read(Int64(offset)..<Int64(end)))
            offset = end
        }
        // AVFoundation-style small re-reads around the play head.
        var generator = SeededGenerator(seed: 9)
        for _ in 0..<500 {
            let lower = Int.random(in: 0..<(size - 2_048), using: &generator)
            #expect(try await source.read(Int64(lower)..<Int64(lower + 2_048)) == data.subdata(in: lower..<lower + 2_048))
        }
        let elapsed = ContinuousClock.now - start
        #expect(collected == data)
        #expect(secrets.readCount - readsBefore == 1, "the file key is unwrapped once, not per request")
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("Encrypted byte source: \(String(format: "%.1f", Double(size) / 1_048_576 / seconds)) MB/s including 500 random reads")
        #expect(elapsed < .seconds(10))
    }
}

@Suite("Database safety")
struct DatabaseSafetyTests {
    @Test func refusesADatabaseFromANewerVersion() throws {
        let directory = DownloadFixtures.temporaryDirectory()
        do {
            let database = try AppDatabase.openShared(directory: directory)
            #expect(database.isNewlyCreated)
            try database.saveCatalog([.track(Fixtures.track("tr_keep"))])
            try database.writer.write { db in
                try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99-from-the-future')")
            }
        }
        #expect(throws: AppDatabase.OpenError.createdByNewerVersion(unknownMigrations: ["v99-from-the-future"])) {
            _ = try AppDatabase.openShared(directory: directory)
        }
        // Nothing was changed: the data is still there.
        let queue = try DatabaseQueue(path: directory.appending(path: "neptone.sqlite").path)
        #expect(try queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM track") } == 1)
    }

    @Test func reopeningIsNotANewInstall() throws {
        let directory = DownloadFixtures.temporaryDirectory()
        _ = try AppDatabase.openShared(directory: directory)
        #expect(try AppDatabase.openShared(directory: directory).isNewlyCreated == false)
    }
}
