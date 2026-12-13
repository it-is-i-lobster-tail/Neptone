import Foundation
import GRDB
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
        #expect(record.profile == AudioProfile("32"), "podcasts default to the standard quality (32 kbps) on Wi-Fi")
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
        settings.musicOverCellular = true
        settings.musicCellularProfile = .low
        await harness.manager.updateSettings(settings)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(await harness.record(song)?.profile == AudioProfile("96"))
        #expect(harness.fetcher.profiles == [AudioProfile("96")])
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

    @Test func cellularGatesEachKindByItsOwnSetting() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000), episode: DownloadFixtures.bytes(20_000)], network: .cellular)
        var settings = await harness.manager.settings()
        settings.musicOverCellular = true
        await harness.manager.updateSettings(settings)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        try await harness.manager.enqueue(DownloadFixtures.request(episode))
        #expect(await harness.wait { records in
            records.first { $0.ref == song }?.state == .completed && records.first { $0.ref == episode }?.state == .waitingForWiFi
        })
        #expect(await harness.record(episode)?.receivedBytes == 0, "a Wi-Fi-only kind fetches nothing on cellular")

        // Turning podcasts on starts the waiting episode without a network change.
        settings.podcastsOverCellular = true
        await harness.manager.updateSettings(settings)
        #expect(await harness.wait { $0.first { $0.ref == episode }?.state == .completed })
    }

    @Test func switchingToCellularPausesOnlyWiFiOnlyKinds() async throws {
        let bookData = DownloadFixtures.bytes(400_000)
        let harness = try DownloadHarness(content: [book: bookData, song: DownloadFixtures.bytes(400_000)], chunkDelay: .milliseconds(5))
        var settings = await harness.manager.settings()
        settings.musicOverCellular = true
        await harness.manager.updateSettings(settings)
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { records in records.count == 2 && records.allSatisfy { $0.receivedBytes > 0 } })

        harness.network.set(.cellular)
        #expect(await harness.wait { records in
            records.first { $0.ref == book }?.state == .waitingForWiFi && records.first { $0.ref == song }?.state == .completed
        })
        harness.network.set(.wifi)
        #expect(await harness.wait { $0.first { $0.ref == book }?.state == .completed })
        #expect(try await harness.decrypted(book) == bookData)
    }

    @Test func turningCellularOffPausesThatKindsTransfer() async throws {
        let harness = try DownloadHarness(content: [book: DownloadFixtures.bytes(400_000)], network: .cellular, chunkDelay: .milliseconds(5))
        var settings = await harness.manager.settings()
        settings.audiobooksOverCellular = true
        await harness.manager.updateSettings(settings)
        try await harness.manager.enqueue(DownloadFixtures.request(book))
        #expect(await harness.wait { ($0.first?.receivedBytes ?? 0) > 0 })
        settings.audiobooksOverCellular = false
        await harness.manager.updateSettings(settings)
        #expect(await harness.wait { $0.first?.state == .waitingForWiFi })
    }

    // MARK: Quality of the network the transfer starts on

    @Test func waitingItemFetchesAtCellularQualityOnceCellularIsAllowed() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)], network: .cellular)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .waitingForWiFi })
        var settings = await harness.manager.settings()
        settings.musicOverCellular = true
        settings.musicCellularProfile = .low
        await harness.manager.updateSettings(settings)
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(harness.fetcher.profiles == [AudioProfile("96")])
        #expect(await harness.record(song)?.profile == AudioProfile("96"))
    }

    @Test func itemQueuedOnCellularUsesWiFiQualityWhenItRunsOnWiFi() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)], network: .cellular)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .waitingForWiFi })
        harness.network.set(.wifi)
        #expect(await harness.wait { $0.first?.state == .completed })
        let wifi = DownloadSettings().profile(for: .music, onCellular: false)
        #expect(harness.fetcher.profiles == [wifi])
        #expect(await harness.record(song)?.profile == wifi)
    }

    @Test func failedThenResumedOnTheOtherNetworkUsesThatNetworksQuality() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)])
        var settings = await harness.manager.settings()
        settings.musicOverCellular = true
        settings.musicCellularProfile = .low
        await harness.manager.updateSettings(settings)
        harness.fetcher.script(.failAfter(bytes: 0))
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .failed })
        harness.network.set(.cellular)
        await harness.manager.resume(song)
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(harness.fetcher.profiles == [DownloadSettings().profile(for: .music, onCellular: false), AudioProfile("96")])
    }

    @Test func partlyTransferredItemRestartsCleanlyAtTheNewProfile() async throws {
        let wifi = DownloadSettings().profile(for: .music, onCellular: false)
        let wifiData = DownloadFixtures.bytes(400_000, seed: 1)
        let cellularData = DownloadFixtures.bytes(300_000, seed: 2)
        let fetcher = FakeDownloadFetcher(content: [:], byProfile: [wifi: [song: wifiData], AudioProfile("96"): [song: cellularData]], delay: .milliseconds(5))
        let harness = try DownloadHarness(content: [:], fetcher: fetcher)
        var settings = await harness.manager.settings()
        settings.musicOverCellular = true
        settings.musicCellularProfile = .low
        await harness.manager.updateSettings(settings)
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { ($0.first?.receivedBytes ?? 0) > 50_000 })
        await harness.manager.pause(song)
        harness.network.set(.cellular)
        await harness.manager.resume(song)
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(fetcher.profiles.last == AudioProfile("96"))
        #expect(fetcher.requestedOffsets.last == 0, "the new profile starts from the first byte")
        #expect(try await harness.decrypted(song) == cellularData, "no bytes of the Wi-Fi file mixed in")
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
        settings.podcastsOverCellular = true
        settings.audiobookCellularProfile = .standard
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
                                onServerContact: { await manager.noteServerContact(serverTime: $0) })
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

        await harness.contact()
        #expect(await harness.manager.playableFile(for: song) != nil)
        harness.clock.advance(by: 29 * 86_400)
        #expect(await harness.manager.offlineAvailability() == .available(daysRemaining: 1))
        harness.clock.advance(by: 2 * 86_400)
        #expect(await harness.manager.offlineAvailability() == .lockedUntilReconnect)
        #expect(await harness.manager.playableFile(for: song) == nil)

        // Winding the clock back doesn't unlock anything.
        harness.clock.advance(by: -30 * 86_400)
        #expect(await harness.manager.offlineAvailability() == .lockedUntilReconnect)

        await harness.contact()
        #expect(await harness.manager.playableFile(for: song) != nil)
    }

    /// The tester's bypass: wind the clock forward, sync, wind it back, then listen offline for
    /// 100 days. Contacts are stamped with the server's (true) time.
    @Test func forwardSyncBackScenarioNeverExtendsTheWindow() async throws {
        let day: TimeInterval = 86_400
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)])
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        let realStart = harness.clock.now()
        var real = realStart

        // Wind forward 100 days and sync: the server says it's really `real`.
        harness.clock.advance(by: 100 * day)
        _ = await harness.manager.offlineAvailability()
        await harness.contact(at: real)
        #expect(await harness.manager.offlineAvailability() == .lockedUntilReconnect, "a forward clock fails closed")

        // Wind back to the true time: still closed until the next real contact.
        harness.clock.set(real)
        #expect(await harness.manager.offlineAvailability() == .lockedUntilReconnect)
        real += 60
        harness.clock.set(real)
        await harness.contact(at: real)
        #expect(await harness.manager.offlineAvailability() == .available(daysRemaining: 30))

        // Now live offline for 100 real days, winding the clock back now and then.
        for elapsedDays in stride(from: 5, through: 100, by: 5) {
            harness.clock.set(real + TimeInterval(elapsedDays) * day)
            harness.monotonic.advance(by: 5 * day)
            let availability = await harness.manager.offlineAvailability()
            if elapsedDays < 30 {
                #expect(availability != .lockedUntilReconnect, "day \(elapsedDays)")
            } else {
                #expect(availability == .lockedUntilReconnect, "day \(elapsedDays)")
            }
            // Wind back to the contact moment: never more time.
            harness.clock.set(real)
            let wound = await harness.manager.offlineAvailability()
            if elapsedDays >= 30 { #expect(wound == .lockedUntilReconnect, "rolled back on day \(elapsedDays)") }
        }
        #expect(await harness.manager.playableFile(for: song) == nil)
    }

    @Test func rollbackWithoutObservationIsCaughtByTheBootClock() async throws {
        let harness = try DownloadHarness(content: [:])
        await harness.contact()
        // 40 real days pass while the app isn't running, and the wall clock is set back so it
        // claims only one day passed. Same boot: the monotonic clock knows better.
        harness.monotonic.advance(by: 40 * 86_400)
        harness.clock.advance(by: 86_400)
        #expect(await harness.manager.offlineAvailability() == .lockedUntilReconnect)
    }

    @Test func reinstallStartsLockedWithNoSecrets() async throws {
        // A previous install left a credential and a master key in the Keychain.
        let secrets = InMemorySecretStore()
        try secrets.set(Data([1]), for: StoreAccountRepository.credentialAccount)
        _ = try DownloadKeyring(secrets: secrets).masterKey(createIfMissing: true)
        let directory = DownloadFixtures.temporaryDirectory()
        try Data("stale".utf8).write(to: directory.appending(path: "old.npte"))

        let database = try AppDatabase(DatabaseQueue(), isNewlyCreated: true)
        let dependencies = try AppDependencies.live(database: database, secrets: secrets, downloadsDirectory: directory)
        #expect(try secrets.data(for: StoreAccountRepository.credentialAccount) == nil)
        #expect(try secrets.data(for: DownloadKeyring.masterKeyAccount) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        #expect(await dependencies.account.state() == .signedOut)
        #expect(await dependencies.downloads.offlineAvailability() == .lockedUntilReconnect)
    }

    @Test func existingDatabaseKeepsSecrets() async throws {
        let secrets = InMemorySecretStore()
        try secrets.set(Data([1]), for: StoreAccountRepository.credentialAccount)
        let database = try AppDatabase(DatabaseQueue(), isNewlyCreated: false)
        _ = try AppDependencies.live(database: database, secrets: secrets, downloadsDirectory: DownloadFixtures.temporaryDirectory())
        #expect(try secrets.data(for: StoreAccountRepository.credentialAccount) == Data([1]))
    }

    @Test func downloadedCopyIsPreferredOverStreaming() async throws {
        let harness = try DownloadHarness(content: [song: DownloadFixtures.bytes(20_000)])
        let resolver = DownloadAwareSourceResolver(downloads: harness.manager, fallback: RemoteSourceResolver())
        #expect(await resolver.source(for: song) == .remote(song, profile: .original))
        try await harness.manager.enqueue(DownloadFixtures.request(song))
        #expect(await harness.wait { $0.first?.state == .completed })
        await harness.contact()
        guard case .encryptedFile(let url) = await resolver.source(for: song) else {
            Issue.record("expected the downloaded file")
            return
        }
        #expect(url.pathExtension == "npte")
    }
}

@Suite("Offline policy")
struct OfflinePolicyTests {
    let server = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 86_400

    func state(server: Date? = nil, wall: Date? = nil, mono: MonotonicReading? = nil) -> OfflineClockState {
        OfflinePolicy.contact(serverTime: server ?? self.server, wallClock: wall ?? server ?? self.server, monotonic: mono)
    }

    @Test func windowCountsDaysRemaining() {
        let s = state()
        #expect(OfflinePolicy.availability(state: s, wallClock: server, monotonic: nil) == .available(daysRemaining: 30))
        #expect(OfflinePolicy.availability(state: s, wallClock: server + 10.5 * day, monotonic: nil) == .available(daysRemaining: 20))
        #expect(OfflinePolicy.availability(state: s, wallClock: server + 30 * day, monotonic: nil) == .lockedUntilReconnect)
        #expect(OfflinePolicy.availability(state: nil, wallClock: server, monotonic: nil) == .lockedUntilReconnect)
    }

    @Test func clockBehindServerAtContactIsCorrected() {
        // Device clock wound back 100 days before syncing: it gains nothing.
        let s = state(wall: server - 100 * day)
        #expect(OfflinePolicy.availability(state: s, wallClock: server - 100 * day + 29 * day, monotonic: nil) == .available(daysRemaining: 1))
        #expect(OfflinePolicy.availability(state: s, wallClock: server - 100 * day + 31 * day, monotonic: nil) == .lockedUntilReconnect)
    }

    @Test func clockAheadOfServerFailsClosed() {
        let s = state(wall: server + 100 * day)
        #expect(OfflinePolicy.availability(state: s, wallClock: server + 100 * day, monotonic: nil) == .lockedUntilReconnect)
        // Putting the clock right without contacting the server doesn't unlock either: the
        // high-water mark remembers the forward time once observed.
        let observed = OfflinePolicy.observe(s, wallClock: server + 100 * day)
        #expect(OfflinePolicy.availability(state: observed, wallClock: server + day, monotonic: nil) == .lockedUntilReconnect)
    }

    @Test func rollbackAfterContactIsCaughtByHighWaterMark() {
        var s = state()
        s = OfflinePolicy.observe(s, wallClock: server + 31 * day)
        #expect(OfflinePolicy.availability(state: s, wallClock: server + day, monotonic: nil) == .lockedUntilReconnect)
    }

    @Test func monotonicFloorCatchesUnobservedRollback() {
        let start = MonotonicReading(bootID: "b1", uptime: 100)
        let s = state(mono: start)
        let later = MonotonicReading(bootID: "b1", uptime: 100 + 31 * day)
        // The wall clock claims only a day passed, but the boot clock says 31.
        #expect(OfflinePolicy.availability(state: s, wallClock: server + day, monotonic: later) == .lockedUntilReconnect)
        // After a reboot the floor no longer applies (different boot).
        let rebooted = MonotonicReading(bootID: "b2", uptime: 5)
        #expect(OfflinePolicy.availability(state: s, wallClock: server + day, monotonic: rebooted) == .available(daysRemaining: 29))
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
        await harness.contact()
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
