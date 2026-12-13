import Foundation
import Testing
@testable import Neptone

@Suite("Download manager")
struct DownloadManagerTests {
    let episode = MediaRef(.podcasts, "ep_1")
    let book = MediaRef(.audiobooks, "bk_1")
    let song = MediaRef(.music, "tr_1")

    @Test func downloadsEncryptsAndVerifies() async throws {
        let data = DownloadFixtures.bytes(200_000)
        let harness = try DownloadHarness(content: [episode: data])
        try await harness.manager.enqueue(DownloadFixtures.request(episode))
        #expect(await harness.wait { $0.first?.state == .completed })

        let record = try #require(await harness.record(episode))
        #expect(record.receivedBytes == 200_000)
        #expect(record.totalBytes == 200_000)
        #expect(record.expectedDigest == ContentDigest.sha256(data))
        #expect(record.profile == .standard, "podcasts default to the standard profile on Wi-Fi")
        #expect(try await harness.decrypted(episode) == data)
        let raw = try Data(contentsOf: await harness.manager.fileURL(record.fileName))
        #expect(raw.range(of: data.prefix(64)) == nil, "nothing is stored in plaintext")
    }

    @Test func resumesFromTheLastDurableByteAfterAFailure() async throws {
        let data = DownloadFixtures.bytes(300_000)
        let harness = try DownloadHarness(content: [book: data])
        harness.fetcher.script(.failAfter(bytes: 150_000))
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { $0.first?.state == .failed })
        #expect(await harness.record(book)?.receivedBytes ?? 0 > 0)

        await harness.manager.resume(book)
        #expect(await harness.wait { $0.first?.state == .completed })
        // 64 KiB chunks: two were complete when the connection dropped at 150 000.
        #expect(harness.fetcher.requestedOffsets == [0, 131_072])
        #expect(try await harness.decrypted(book) == data)
    }

    @Test func pauseResumeAndCancel() async throws {
        let data = DownloadFixtures.bytes(400_000)
        let harness = try DownloadHarness(content: [book: data], chunkDelay: .milliseconds(5))
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { ($0.first?.receivedBytes ?? 0) >= 65_536 })
        await harness.manager.pause(book)
        #expect(await harness.record(book)?.state == .paused)
        let pausedAt = try #require(await harness.record(book)?.receivedBytes)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await harness.record(book)?.state == .paused, "a paused download stays paused")

        await harness.manager.resume(book)
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(harness.fetcher.requestedOffsets.last ?? 0 >= pausedAt)
        #expect(try await harness.decrypted(book) == data)

        let fileName = try #require(await harness.record(book)?.fileName)
        await harness.manager.cancel(book)
        #expect(await harness.manager.downloads().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: await harness.manager.fileURL(fileName).path))
    }

    @Test func persistsAcrossLaunches() async throws {
        let data = DownloadFixtures.bytes(400_000)
        let database = try AppDatabase.inMemory()
        let directory = DownloadFixtures.temporaryDirectory()
        let secrets = InMemorySecretStore()
        let first = try DownloadHarness(content: [book: data], chunkDelay: .milliseconds(5),
                                        database: database, directory: directory, secrets: secrets)
        try await first.manager.enqueue(DownloadFixtures.request(book))
        #expect(await first.wait { ($0.first?.receivedBytes ?? 0) >= 131_072 })
        // The app is killed mid-transfer: simulate by pausing work and marking the row in flight.
        await first.manager.pause(book)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE download SET state = 'downloading'")
        }

        let fetcher = FakeDownloadFetcher(content: [book: data])
        let second = try DownloadHarness(content: [:], database: database, directory: directory, fetcher: fetcher, secrets: secrets)
        await second.manager.start()
        #expect(await second.wait { $0.first?.state == .completed })
        #expect(try #require(fetcher.requestedOffsets.first) >= 131_072, "resumed, not restarted")
        let record = try #require(await second.record(book))
        let reader = try EncryptedFileReader(url: await second.manager.fileURL(record.fileName), keyring: DownloadKeyring(secrets: secrets))
        #expect(try reader.read(0..<reader.plaintextLength) == data)
    }

    @Test func checksumMismatchRefetches() async throws {
        let data = DownloadFixtures.bytes(100_000)
        let harness = try DownloadHarness(content: [song: data])
        harness.fetcher.script(.corrupt)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(harness.fetcher.requestedOffsets == [0, 0], "corrupt file deleted and fetched again from the start")
        #expect(await harness.record(song)?.attempts == 1)
        #expect(try await harness.decrypted(song) == data)
    }

    @Test func persistentMismatchFails() async throws {
        let data = DownloadFixtures.bytes(50_000)
        let harness = try DownloadHarness(content: [song: data])
        harness.fetcher.script(.corrupt, .corrupt, .corrupt)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .failed })
        let record = try #require(await harness.record(song))
        #expect(record.attempts == DownloadManager.maxVerificationAttempts)
        #expect(record.failureReason?.contains("checksum") == true)
        #expect(!FileManager.default.fileExists(atPath: await harness.manager.fileURL(record.fileName).path))
    }

    @Test func expectedDigestFromCatalogWinsOverTheTransport() async throws {
        let data = DownloadFixtures.bytes(30_000)
        let harness = try DownloadHarness(content: [song: data])
        try await harness.manager.enqueue(DownloadFixtures.request(song, digest: ContentDigest.sha256(Data("other".utf8))))
        #expect(await harness.wait { $0.first?.state == .failed })
        #expect(harness.fetcher.requestedOffsets.count == DownloadManager.maxVerificationAttempts)
    }

    @Test func wifiOnlyHoldsDownloadsOnCellular() async throws {
        let data = DownloadFixtures.bytes(50_000)
        let harness = try DownloadHarness(content: [episode: data], network: .cellular)
        try await harness.manager.enqueue(DownloadFixtures.request(episode))
        #expect(await harness.wait { $0.first?.state == .waitingForWiFi })
        #expect(harness.fetcher.requestedOffsets.isEmpty)

        harness.network.set(.wifi)
        #expect(await harness.wait { $0.first?.state == .completed })
    }

    @Test func cellularUsesTheCellularProfileWhenAllowed() async throws {
        let data = DownloadFixtures.bytes(20_000)
        let harness = try DownloadHarness(content: [song: data], network: .cellular)
        var settings = await harness.manager.settings()
        settings.wifiOnly = false
        settings.cellularProfile = .low
        await harness.manager.updateSettings(settings)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(await harness.record(song)?.profile == .low)
        #expect(harness.fetcher.profiles == [.low])
    }

    @Test func switchingToCellularPausesActiveTransfers() async throws {
        let data = DownloadFixtures.bytes(400_000)
        let harness = try DownloadHarness(content: [book: data], chunkDelay: .milliseconds(5))
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { ($0.first?.receivedBytes ?? 0) > 0 })
        harness.network.set(.cellular)
        #expect(await harness.wait { $0.first?.state == .waitingForWiFi })
        harness.network.set(.wifi)
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(try await harness.decrypted(book) == data)
    }

    @Test func storageCapHoldsDownloadsUntilRaised() async throws {
        let data = DownloadFixtures.bytes(300_000)
        let harness = try DownloadHarness(content: [book: data])
        var settings = await harness.manager.settings()
        settings.storageCapBytes = 100_000
        await harness.manager.updateSettings(settings)
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { $0.first?.state == .waitingForStorage })
        #expect(await harness.record(book)?.failureReason?.contains("limit") == true)

        settings.storageCapBytes = nil
        await harness.manager.updateSettings(settings)
        #expect(await harness.wait { $0.first?.state == .completed })
    }

    @Test func lowFreeSpaceHoldsDownloads() async throws {
        let harness = try DownloadHarness(content: [book: DownloadFixtures.bytes(10_000)], storage: 100 * 1_024 * 1_024)
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { $0.first?.state == .waitingForStorage })
        #expect(await harness.record(book)?.failureReason?.contains("free space") == true)
    }

    @Test func settingsPersist() async throws {
        let harness = try DownloadHarness(content: [:])
        var settings = DownloadSettings()
        settings.wifiOnly = false
        settings.audiobookProfile = .original
        settings.storageCapBytes = 5 * 1_024 * 1_024 * 1_024
        await harness.manager.updateSettings(settings)
        let reopened = try DownloadHarness(content: [:], database: harness.database)
        #expect(await reopened.manager.settings() == settings)
    }

    @Test func newServerVersionReplacesTheDownload() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)])
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        let oldFile = try #require(await harness.record(song)?.fileName)
        var request = DownloadFixtures.request(song)
        request.audioVersion = "v2"
        try await harness.manager.enqueue(request)
        #expect(await harness.wait { $0.first?.state == .completed && $0.first?.audioVersion == "v2" })
        #expect(!FileManager.default.fileExists(atPath: await harness.manager.fileURL(oldFile).path))
    }

    @Test func eraseOnRevocationRemovesFilesAndMasterKey() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000), book: DownloadFixtures.bytes(20_000)])
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { $0.count == 2 && $0.allSatisfy { $0.state == .completed } })

        await harness.manager.eraseAll()
        #expect(await harness.manager.downloads().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.directory.path).isEmpty)
        #expect(try harness.secrets.data(for: DownloadKeyring.masterKeyAccount) == nil)
    }

    @Test func followsAccountGrantsAndSignOut() async throws {
        let database = try AppDatabase.inMemory()
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000), book: DownloadFixtures.bytes(20_000)],
                                          database: database)
        let account = StoreAccountRepository(database: database, secrets: InMemorySecretStore())
        let server = ServerAccount(serverName: "Home", apiAddress: "home.example:443", deviceID: "d1",
                                   grants: [Grant(libraryID: "l1", kind: .music), Grant(libraryID: "l2", kind: .audiobooks)])
        try await account.signIn(EnrollmentResult(account: server, credential: Data([1])))
        let follower = Task { await harness.manager.follow(account) }
        defer { follower.cancel() }
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { $0.count == 2 && $0.allSatisfy { $0.state == .completed } })

        var reduced = server
        reduced.grants = [Grant(libraryID: "l1", kind: .music)]
        try await account.signIn(EnrollmentResult(account: reduced, credential: Data([1])))
        #expect(await harness.wait { $0.map(\.ref) == [song] }, "audiobook grant removed")

        await account.markRevoked()
        #expect(await harness.wait { $0.isEmpty })
    }

    @Test func purgeErasesDeletedItems() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000), book: DownloadFixtures.bytes(20_000)])
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { $0.count == 2 && $0.allSatisfy { $0.state == .completed } })
        await harness.manager.purge([book])
        #expect(await harness.manager.downloads().map(\.ref) == [song])
    }

    @Test func syncEngineDeletionsPurgeDownloads() async throws {
        let database = try AppDatabase.inMemory()
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)], database: database)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })

        let remote = FakeRemoteAPI()
        await remote.publish([.track(Fixtures.track("tr_1"))])
        let manager = harness.manager
        let engine = SyncEngine(database: database, remote: remote,
                                onItemsDeleted: { await manager.purge(Set($0)) },
                                onServerContact: { await manager.noteServerContact() })
        _ = try await engine.sync()
        await remote.delete([EntityKey(type: .track, id: "tr_1")])
        _ = try await engine.sync()
        #expect(await harness.manager.downloads().isEmpty)
        if case .available(let days) = await harness.manager.offlineAvailability() {
            #expect(days == 30)
        } else {
            Issue.record("server contact should open the offline window")
        }
    }

    @Test func offlineRuleLocksPlaybackAfter30DaysEvenWithClockRollback() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)])
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(await harness.manager.playableFile(for: song) == nil, "never contacted the server")

        await harness.manager.noteServerContact()
        #expect(await harness.manager.playableFile(for: song) != nil)
        harness.clock.advance(by: 29 * 86_400)
        #expect(await harness.manager.offlineAvailability() == .available(daysRemaining: 1))
        harness.clock.advance(by: 2 * 86_400)
        #expect(await harness.manager.offlineAvailability() == .lockedUntilReconnect)
        #expect(await harness.manager.playableFile(for: song) == nil)

        // Winding the clock back doesn't unlock anything.
        harness.clock.advance(by: -30 * 86_400)
        #expect(await harness.manager.offlineAvailability() == .lockedUntilReconnect)

        await harness.manager.noteServerContact()
        #expect(await harness.manager.playableFile(for: song) != nil)
    }

    @Test func downloadedCopyIsPreferredOverStreaming() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)])
        let resolver = DownloadAwareSourceResolver(downloads: harness.manager, fallback: RemoteSourceResolver())
        #expect(await resolver.source(for: song) == .remote(song, profile: .original))
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        await harness.manager.noteServerContact()
        guard case .encryptedFile(let url) = await resolver.source(for: song) else {
            Issue.record("expected the downloaded file")
            return
        }
        #expect(url.pathExtension == "npte")
    }
}

@Suite("Offline policy")
struct OfflinePolicyTests {
    let contact = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func windowCountsDaysRemaining() {
        #expect(OfflinePolicy.availability(lastServerContact: contact, highWaterMark: contact, now: contact) == .available(daysRemaining: 30))
        #expect(OfflinePolicy.availability(lastServerContact: contact, highWaterMark: nil, now: contact + 10.5 * 86_400) == .available(daysRemaining: 20))
        #expect(OfflinePolicy.availability(lastServerContact: contact, highWaterMark: nil, now: contact + 30 * 86_400) == .lockedUntilReconnect)
        #expect(OfflinePolicy.availability(lastServerContact: nil, highWaterMark: nil, now: contact) == .lockedUntilReconnect)
    }

    @Test func clockRollbackUsesHighWaterMark() {
        let mark = contact + 31 * 86_400
        #expect(OfflinePolicy.availability(lastServerContact: contact, highWaterMark: mark, now: contact + 86_400) == .lockedUntilReconnect)
        #expect(OfflinePolicy.effectiveNow(wallClock: contact, highWaterMark: mark) == mark)
        #expect(OfflinePolicy.effectiveNow(wallClock: mark + 1, highWaterMark: mark) == mark + 1)
    }

    @Test func clockBeforeLastContactIsNotExtraTime() {
        // A clock set before the last contact (with no newer mark) counts as zero elapsed.
        #expect(OfflinePolicy.availability(lastServerContact: contact, highWaterMark: contact, now: contact - 5 * 86_400) == .available(daysRemaining: 30))
    }
}

@Suite("Encrypted playback")
@MainActor
struct EncryptedPlaybackTests {
    @Test func playsADownloadedFileThroughTheResourceLoader() async throws {
        let ref = MediaRef(.audiobooks, "bk_tone")
        let tone = try Data(contentsOf: AudioFixtures.toneA)
        let harness = try DownloadHarness(content: [ref: tone])
        try await harness.manager.enqueue(DownloadFixtures.request(ref))
        #expect(await harness.wait { $0.first?.state == .completed })
        await harness.manager.noteServerContact()
        let url = try #require(await harness.manager.playableFile(for: ref))
        let keyring = harness.keyring

        let engine = AVPlaybackEngine(
            dataProvider: UnavailableMediaDataProvider(),
            encryptedFileSource: { EncryptedFileByteSource(url: $0, keyring: keyring) },
            audioSession: NoAudioSession(), timeInterval: 0.1
        )
        engine.load(.fixture(ref, source: .encryptedFile(url), duration: 12), at: 0, autoplay: true)
        #expect(await waitUntil { engine.status == .playing && engine.currentTime > 0.2 })
        engine.seek(to: 10)
        #expect(await waitUntil { engine.currentTime >= 10.1 })
        engine.stop()
    }
}
