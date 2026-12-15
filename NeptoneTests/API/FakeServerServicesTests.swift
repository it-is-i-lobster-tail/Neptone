import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Neptone

/// Server downloads, account refresh, search/home, artwork and streaming profile choice
/// against the stateful fake.
struct ServerDownloadTests {
    private func harness(_ server: FakeNeptoneServer, network: NetworkStatus = .wifi) throws -> DownloadHarness {
        try DownloadHarness(content: [:], network: network, fetcher: nil, serverFetcher: ServerDownloadFetcher(http: server, rangeSize: 8 * 1_024, pollSeconds: 0))
    }

    private func request(_ ref: MediaRef) -> DownloadRequest {
        DownloadRequest(ref: ref, title: ref.id, audioVersion: "v1", expectedDigest: nil)
    }

    private actor RoutingProbe: AuthenticatedHTTP {
        let server = FakeNeptoneServer()
        private(set) var modules: [String?] = []
        private(set) var ranges: [HTTPRequest] = []
        var conflicts: [String]

        init(conflicts: [String] = []) {
            self.conflicts = conflicts
        }

        func send(_ request: HTTPRequest, body: HTTPBody?) async throws -> AuthenticatedHTTPResponse {
            modules.append(request.headerFields[HTTPField.Name("X-Neptone-Download-Module")!])
            if request.headerFields[.range] != nil {
                ranges.append(request)
                if !conflicts.isEmpty {
                    let code = conflicts.removeFirst()
                    return AuthenticatedHTTPResponse(
                        response: HTTPResponse(status: .conflict, headerFields: [.retryAfter: "1"]),
                        body: HTTPBody(#"{"code":"\#(code)"}"#)
                    )
                }
            }
            return try await server.send(request, body: body)
        }
    }

    @Test(arguments: [
        MediaRef(.music, FakeNeptoneServer.trackIDs[0]),
        MediaRef(.podcasts, FakeNeptoneServer.episodeIDs[0]),
        MediaRef(.audiobooks, FakeNeptoneServer.bookID)
    ])
    func downloadRoutesByKindExceptGlobalList(ref: MediaRef) async throws {
        let probe = RoutingProbe()
        let fetcher = ServerDownloadFetcher(http: probe, pollSeconds: 0)
        let profile = AudioProfile("64")
        let info = try await fetcher.contentInfo(for: ref, profile: profile)
        for try await _ in fetcher.bytes(for: ref, profile: profile, from: 0, length: info.length) {}
        let digest = try #require(info.digest)
        await fetcher.confirm(ref, profile: profile, digest: digest)
        // A fresh fetcher must recover the kind even for a previous run's job.
        await ServerDownloadFetcher(http: probe).release(ref)

        let requests = await probe.server.requests
        let modules = await probe.modules
        #expect(requests.contains { $0.contains("wait=") })
        #expect(requests.contains { $0.contains("/files/") })
        #expect(requests.contains { $0.hasSuffix("/confirm") })
        #expect(requests.contains { $0.hasPrefix("DELETE ") })
        #expect(requests.count == modules.count)
        for (request, module) in zip(requests, modules) {
            let list = request.hasPrefix("GET /v1/me/downloads?")
            #expect(module == (list ? nil : ref.kind.rawValue), "\(request)")
        }
    }

    @Test func coldReplicaRetriesOnlyTheRequestedRange() async throws {
        let probe = RoutingProbe(conflicts: ["download_not_ready"])
        let fetcher = ServerDownloadFetcher(http: probe)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[0])
        let info = try await fetcher.contentInfo(for: track, profile: .original)
        let start = ContinuousClock.now
        var received = Data()
        for try await chunk in fetcher.bytes(for: track, profile: .original, from: 1024, length: info.length) {
            received += chunk
        }
        #expect(start.duration(to: .now) >= .seconds(1))
        let expected = try #require(await probe.server.audioBytes(track.id))
        #expect(received == expected.dropFirst(1024))
        let ranges = await probe.ranges
        #expect(ranges.count == 2)
        #expect(ranges.first == ranges.last)
        #expect(ranges.first?.headerFields[.ifRange] != nil)
    }

    @Test(arguments: ["media_revision_changed", "download_not_ready"])
    func fileConflictsStopAtRevisionChangeOrRetryLimit(code: String) async throws {
        let probe = RoutingProbe(conflicts: [code, code])
        let fetcher = ServerDownloadFetcher(http: probe, maxPolls: 1)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[0])
        let info = try await fetcher.contentInfo(for: track, profile: .original)
        let stale = code == "media_revision_changed"
        let expected: ServerDownloadError = stale ? .stale : .notReady
        await #expect(throws: expected) {
            for try await _ in fetcher.bytes(for: track, profile: .original, from: 0, length: info.length) {}
        }
        #expect(await probe.ranges.count == (stale ? 1 : 2))
    }

    @Test func originalDownloadIsFetchedVerifiedStoredAndConfirmed() async throws {
        let server = FakeNeptoneServer()
        let harness = try harness(server)
        var settings = await harness.manager.settings()
        settings.musicProfile = .original
        await harness.manager.updateSettings(settings)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[0])

        try await harness.manager.enqueue(request(track))

        let finished = await harness.wait { $0.first?.state == .completed }
        let outcome = await harness.record(track)
        #expect(finished, "\(String(describing: outcome))")
        let expected = try #require(await server.audioBytes(track.id))
        #expect(try await harness.decrypted(track) == expected)
        let record = try #require(await harness.record(track))
        #expect(record.expectedDigest == ContentDigest.sha256(expected))
        #expect(await harness.waitFor { await server.confirmedDownloads() == [track.id] })
        #expect(await server.requests.contains { $0.contains("bytes") == false && $0.hasPrefix("POST /v1/me/downloads/") && $0.hasSuffix("/confirm") })
    }

    @Test func transcodedProfileWaitsForTheServerThenDownloads() async throws {
        let server = FakeNeptoneServer()
        await server.setTranscodePolls(3)
        let harness = try harness(server)
        let episode = MediaRef(.podcasts, FakeNeptoneServer.episodeIDs[0])

        try await harness.manager.enqueue(request(episode))

        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(await harness.record(episode)?.profile == AudioProfile("32"))
        let polls = await server.requests.filter { $0.hasPrefix("GET /v1/me/downloads/") && $0.contains("wait=") }
        #expect(polls.count == 3)
        #expect(await server.requests.contains { $0.hasPrefix("POST /v1/me/downloads") })
    }

    @Test func staleFileStopsTheTransferAndARetryRequestsAgain() async throws {
        let server = FakeNeptoneServer()
        let fetcher = ServerDownloadFetcher(http: server, rangeSize: 4_096, pollSeconds: 0)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[1])
        let info = try await fetcher.contentInfo(for: track, profile: .original)
        await server.markDownloadsStale(itemID: track.id)

        await #expect(throws: ServerDownloadError.stale) {
            for try await _ in fetcher.bytes(for: track, profile: .original, from: 0, length: info.length) {}
        }

        let again = try await fetcher.contentInfo(for: track, profile: .original)
        #expect(again.digest == info.digest)
        #expect(await server.downloadCount() == 2, "a fresh request replaced the stale one")
    }

    @Test func resumeFetchesFromTheDurableOffset() async throws {
        let server = FakeNeptoneServer()
        let fetcher = ServerDownloadFetcher(http: server, rangeSize: 5_000, pollSeconds: 0)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[2])
        let info = try await fetcher.contentInfo(for: track, profile: .original)
        var received = Data()
        for try await chunk in fetcher.bytes(for: track, profile: .original, from: 12_345, length: info.length) { received += chunk }
        let expected = try #require(await server.audioBytes(track.id))
        #expect(received == expected.suffix(from: 12_345))
        #expect(info.contentType == "public.mp3")
        #expect(info.isByteRangeAccessSupported)
    }

    @Test func removeAllListsServerDownloadsOnceAndDeletesEveryProfile() async throws {
        let server = FakeNeptoneServer()
        let harness = try harness(server)
        let tracks = FakeNeptoneServer.trackIDs.prefix(3).map { MediaRef(.music, $0) }
        for track in tracks { try await harness.manager.enqueue(request(track)) }
        #expect(await harness.wait { $0.count == 3 && $0.allSatisfy { $0.state == .completed } })
        // An earlier run asked for the first track at another profile.
        let earlier = ServerDownloadFetcher(http: server, rangeSize: 8 * 1_024, pollSeconds: 0)
        _ = try await earlier.contentInfo(for: tracks[0], profile: AudioProfile("96"))
        #expect(await server.downloadCount() == 4)

        let listsBefore = await server.listDownloadCalls
        await harness.manager.removeAll()
        #expect(await harness.waitFor { await server.downloadCount() == 0 }, "every server download of every item, whatever its profile")
        #expect(await server.listDownloadCalls - listsBefore == 1, "one listing for the whole Remove All")
    }

    @Test func removingADownloadDeletesTheServerRequest() async throws {
        let server = FakeNeptoneServer()
        let harness = try harness(server)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[0])
        try await harness.manager.enqueue(request(track))
        #expect(await harness.wait { $0.first?.state == .completed })
        #expect(await server.downloadCount() == 1)

        await harness.manager.cancel(track)

        #expect(await harness.waitFor { await server.downloadCount() == 0 })
    }

    @Test func multiFileBooksFailWithAClearReason() async throws {
        let server = FakeNeptoneServer()
        let harness = try harness(server)
        let book = MediaRef(.audiobooks, FakeNeptoneServer.longBookID)

        try await harness.manager.enqueue(request(book))

        #expect(await harness.wait { $0.first?.state == .failed })
        #expect(await harness.record(book)?.failureReason == ServerDownloadError.multiFileBook.reason)
    }

    @Test func liveStreamsAreNeverStored() async throws {
        let live = LiveStreamFetcher()
        let harness = try DownloadHarness(content: [:], fetcher: nil, serverFetcher: live)
        let track = MediaRef(.music, "live")

        try await harness.manager.enqueue(request(track))

        #expect(await harness.wait { $0.first?.state == .failed })
        #expect(live.byteRequests == 0)
    }
}

/// Answers like an uncached transcode served live: no length, no ranges.
final class LiveStreamFetcher: DownloadFetcher, @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    var byteRequests: Int { lock.withLock { requests } }

    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        MediaContentInfo(length: 0, contentType: "public.mp3", digest: nil, isByteRangeAccessSupported: false)
    }

    func bytes(for ref: MediaRef, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error> {
        lock.withLock { requests += 1 }
        return AsyncThrowingStream { $0.finish() }
    }
}

struct AccountRefreshTests {
    private func signedIn() async throws -> (AppDatabase, StoreAccountRepository) {
        let database = try AppDatabase.inMemory()
        let account = StoreAccountRepository(database: database, secrets: InMemorySecretStore())
        try await account.signIn(EnrollmentResult(
            account: ServerAccount(serverName: "Fake", apiAddress: "127.0.0.1:1", deviceID: "", grants: []),
            credential: Data([1, 2, 3])
        ))
        return (database, account)
    }

    @Test func successfulPullDoesNotSuppressRetryOfLostPushReceipt() async throws {
        let (database, account) = try await signedIn()
        let remote = FakeRemoteAPI()
        let repo = StoreListeningStateRepository(database: database)
        try await repo.saveProgress(MediaRef(.audiobooks, "book"), position: 12, isFinished: false, sync: true)
        let key = try #require(try database.outboxEntries().first?.id)
        await remote.failNextSends([.lostResponse])
        let session = ServerSession(http: FakeNeptoneServer(), database: database, account: account,
                                    downloads: nil, engine: SyncEngine(database: database, remote: remote),
                                    retryDelays: [.milliseconds(20)])
        let runner = Task { await session.run() }
        defer { runner.cancel() }
        for _ in 0..<200 {
            if try database.outboxEntries().isEmpty, await session.lastError == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await remote.sentKeys == [key, key])
        #expect(await remote.appliedMutations.count == 1)
        #expect(try database.outboxEntries().isEmpty)
        #expect(await session.lastError == nil)
    }

    @Test func refreshUpdatesGrantsFeaturesAndCertificateDates() async throws {
        let server = FakeNeptoneServer()
        let (database, account) = try await signedIn()
        let session = ServerSession(http: server, database: database, account: account, downloads: nil, engine: nil)

        #expect(await session.refresh())

        let state = await account.state()
        guard case .signedIn(let refreshed) = state else { Issue.record("expected signed in, got \(state)"); return }
        #expect(refreshed.serverName == "Fake", "enrollment details are kept")
        #expect(refreshed.deviceID == server.deviceID)
        #expect(refreshed.displayName == "Fake Listener")
        #expect(refreshed.certificateNotAfter != nil)
        #expect(Set(refreshed.grants.map(\.kind)) == [.music, .audiobooks, .podcasts])
    }

    @Test func revokedDisabledAndExpiredReachTheAccount() async throws {
        let server = FakeNeptoneServer()
        let (database, account) = try await signedIn()
        let session = ServerSession(http: server, database: database, account: account, downloads: nil, engine: nil)

        await server.set(accountDisabled: true)
        #expect(await session.refresh() == false)
        guard case .disabled = await account.state() else { Issue.record("expected disabled"); return }

        await server.set(accountDisabled: false)
        #expect(await session.refresh(), "a re-enabled account recovers on the next refresh")
        guard case .signedIn = await account.state() else { Issue.record("expected signed in again"); return }

        await server.set(certificateExpired: true)
        #expect(await session.refresh() == false)
        guard case .needsReenrollment = await account.state() else { Issue.record("expected re-enrollment"); return }

        let (database2, account2) = try await signedIn()
        let other = ServerSession(http: server, database: database2, account: account2, downloads: nil, engine: nil)
        await server.set(deviceDenied: true, certificateExpired: false)
        #expect(await other.refresh() == false)
        guard case .revoked = await account2.state() else { Issue.record("expected revoked"); return }
    }

    @Test func featuresHideKindsTheServerLacks() {
        var account = ServerAccount(serverName: "s", apiAddress: "a", deviceID: "d", grants: [])
        #expect(account.serves(.podcasts), "unknown before the first /me")
        account.features = ["music", "audiobook"]
        #expect(account.serves(.music))
        #expect(account.serves(.audiobooks))
        #expect(!account.serves(.podcasts))
    }
}

struct CatalogServiceTests {
    @Test func searchUsesTheServerAndFallsBackToTheStoreOffline() async throws {
        let server = FakeNeptoneServer()
        let database = try AppDatabase.inMemory()
        _ = try await SyncEngine(database: database, remote: LiveRemoteAPI(http: server, catalog: StoreCatalogLookup(database: database))).pull()
        let service = CatalogService(http: server, database: database)

        let online = await service.search("tone")
        #expect(!online.isLocal)
        #expect(online.hits.count == 3)

        await server.set(unreachable: true)
        let offline = await service.search("Closing")
        #expect(offline.isLocal)
        #expect(offline.hits.contains { if case .track(let track) = $0 { track.title == "Closing Tone" } else { false } })
        let books = await service.search("fake book")
        #expect(books.hits.contains { $0.mediaKind == .audiobooks })
    }

    @Test func homeIsCachedForOfflineLaunches() async throws {
        let server = FakeNeptoneServer()
        let database = try AppDatabase.inMemory()
        let service = CatalogService(http: server, database: database)
        let online = try #require(await service.home())
        #expect(online.recentlyAdded.count == 3)

        await server.set(unreachable: true)
        #expect(await service.home() == online)
    }

    @Test func artworkIsFetchedOnceThenServedFromDisk() async throws {
        let server = FakeNeptoneServer()
        let directory = DownloadFixtures.temporaryDirectory()
        let loader = RemoteArtworkLoader(http: server, directory: directory)
        let ref = ArtworkRef(contentHash: "sha256:" + FakeNeptoneServer.artworkHash)

        let first = try #require(await loader.cachedImageData(for: ref))
        #expect(first.starts(with: [0xFF, 0xD8, 0xFF]))
        await server.set(unreachable: true)
        #expect(await loader.cachedImageData(for: ref) == first)
        #expect(await server.requests.filter { $0.hasPrefix("GET /v1/artwork/") } == ["GET /v1/artwork/\(FakeNeptoneServer.artworkHash)?size=600"])
        #expect(await loader.cachedImageData(for: ArtworkRef(contentHash: "sha256:" + String(repeating: "cd", count: 32))) == nil)
    }
}

struct StreamingProfileTests {
    private func selector(_ server: FakeNeptoneServer, network: NetworkStatus) async throws -> (StreamingProfileSelector, AppDatabase) {
        let database = try AppDatabase.inMemory()
        _ = try await SyncEngine(database: database, remote: LiveRemoteAPI(http: server, catalog: StoreCatalogLookup(database: database))).pull()
        return (StreamingProfileSelector(http: server, database: database, network: ManualNetworkMonitor(network)), database)
    }

    @Test func wifiStreamsTheOriginalByDefault() async throws {
        let (selector, _) = try await selector(FakeNeptoneServer(), network: .wifi)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[0])
        #expect(await selector.choose(for: track) == (track, .original))
    }

    @Test func cellularPicksAnOfferedProfilePerKind() async throws {
        let (selector, _) = try await selector(FakeNeptoneServer(), network: .cellular)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[0])
        let episode = MediaRef(.podcasts, FakeNeptoneServer.episodeIDs[0])
        #expect(await selector.choose(for: track).profile == AudioProfile("160"))
        #expect(await selector.choose(for: episode).profile == AudioProfile("32"))
        await selector.setQuality(PlaybackQuality(wifi: .original, cellular: .high))
        #expect(await selector.choose(for: episode).profile == AudioProfile("64"))
    }

    @Test func aProfilePickedFromTheServersLadderIsAskedFor() async throws {
        let (selector, _) = try await selector(FakeNeptoneServer(), network: .wifi)
        let track = MediaRef(.music, FakeNeptoneServer.trackIDs[0])
        var quality = PlaybackQuality()
        quality.music.wifiProfile = AudioProfile("96")
        await selector.setQuality(quality)
        #expect(await selector.choose(for: track).profile == AudioProfile("96"))

        // Labels and ladders come from /v1/me.
        #expect(AudioProfile("96").label(lossyCodec: "opus-mp4") == "96 kbps · Opus")
        #expect(AudioProfile("160").label(lossyCodec: "aac") == "160 kbps · AAC")
        #expect(AudioProfile.flac.label(lossyCodec: nil) == "Lossless · FLAC")
        var account = ServerAccount(serverName: "Home", apiAddress: "h:1", deviceID: "d", grants: [])
        account.transcodingProfiles = [.podcasts: [AudioProfile("64"), AudioProfile("32")]]
        let ladders = ServerQualityLadders(account: account)
        #expect(ladders.ladder(for: .podcasts) == [.original, AudioProfile("64"), AudioProfile("32")])
        #expect(ladders.ladder(for: .music) == nil, "no ladder: the fixed choices")

        // Each kind has its own cellular choice from its own ladder.
        var downloads = DownloadSettings()
        downloads.profileChoices["cellular.music"] = AudioProfile("160")
        downloads.profileChoices["cellular.podcasts"] = AudioProfile("32")
        #expect(downloads.profile(for: .music, onCellular: true) == AudioProfile("160"))
        #expect(downloads.profile(for: .podcasts, onCellular: true) == AudioProfile("32"))
        #expect(downloads.profile(for: .audiobooks, onCellular: true) == AudioQuality.low.profile(for: .audiobooks))
    }

    @Test func booksStreamTheirTrackAndUnknownOffersFallBackToTheOriginal() async throws {
        let server = FakeNeptoneServer()
        let (selector, _) = try await selector(server, network: .cellular)
        let choice = await selector.choose(for: MediaRef(.audiobooks, FakeNeptoneServer.bookID))
        #expect(choice.ref == MediaRef(.audiobooks, FakeNeptoneServer.bookTrackID))
        #expect(choice.profile == AudioProfile("32"))

        await server.set(unreachable: true)
        let offline = await selector.choose(for: MediaRef(.music, FakeNeptoneServer.trackIDs[2]))
        #expect(offline.profile == .original)
    }

    @Test func qualityResolvesToTheBestOfferedAtOrBelowTarget() {
        let offered = [AudioProfile.original, AudioProfile("96"), AudioProfile("24")]
        #expect(AudioQuality.standard.resolve(for: .music, offered: offered) == AudioProfile("96"))
        #expect(AudioQuality.low.resolve(for: .podcasts, offered: offered) == AudioProfile("24"))
        #expect(AudioQuality.high.resolve(for: .music, offered: [.original]) == .original)
    }

    @Test func dataSaverTakesTheSmallestLossyAboveItRatherThanTheOriginal() {
        // Nothing at or below 24 kbps: the smallest lossy profile above it, never the original.
        let offered = [AudioProfile.original, AudioProfile("160"), AudioProfile("96")]
        #expect(AudioProfile("24").resolve(offered: offered) == AudioProfile("96"))
        #expect(AudioQuality.low.resolve(for: .podcasts, offered: [.original, AudioProfile("64"), AudioProfile("32")]) == AudioProfile("32"))
        // The original only when nothing lossy is offered.
        #expect(AudioProfile("24").resolve(offered: [.original]) == .original)
        #expect(AudioProfile("24").resolve(offered: [.original, .flac]) == .original)
        #expect(AudioProfile.flac.resolve(offered: [.original, AudioProfile("320"), AudioProfile("96")]) == AudioProfile("320"))
    }
}
