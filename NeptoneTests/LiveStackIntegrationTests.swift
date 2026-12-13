import AVFoundation
import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Neptone

/// The app's whole live stack (`AppDependencies.live` over `Transport`) against the real
/// NeptoneD that `Transport/run-integration.sh` starts: enroll with pasted QR text, `/v1/me`,
/// sync, stream the original and a transcoded profile (live, `?t=` seek, then cached with byte
/// ranges), download with confirm, play the download offline, revoke. Skipped without the
/// testbed.
@Suite("NeptoneD live stack", .serialized, .enabled(if: Testbed.enabled), .timeLimit(.minutes(5)))
@MainActor
struct LiveStackIntegrationTests {
    let clock = ContinuousClock()

    @Test func enrollSyncStreamDownloadOfflineAndRevoke() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "neptone-live-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let secrets = InMemorySecretStore()
        let database = try AppDatabase.inMemory()
        let transport = Transport(secrets: secrets)
        let dependencies = try AppDependencies.live(database: database, secrets: secrets, transport: transport, downloadsDirectory: scratch)
        let background = Task { await dependencies.runBackgroundServices() }
        defer { background.cancel() }

        // Enroll with the QR text exactly as pasted, through the sign-in screen's path.
        let text = try await Testbed.enrollment()
        let result = try await dependencies.enrollment.enroll(try EnrollmentPayload.parse(text), deviceName: "Integration iPhone")
        try await dependencies.account.signIn(result)
        guard case .signedIn(let account) = await dependencies.account.state() else {
            Issue.record("not signed in")
            return
        }

        // /v1/me and a full sync through the API client.
        let server = try #require(dependencies.server)
        let refreshed = await server.refresh()
        let refreshError = await server.lastError
        #expect(refreshed, "refresh failed: \(String(describing: refreshError))")
        let books = try await database.writer.read { db in try Book.fetchAll(db) }
        let fixture = try #require(books.first { $0.title == "Fixture Book" }, "synced \(books.map(\.title))")
        let single = try #require(books.first { $0.title == "Single Book" })
        print("integration: synced \(books.count) books for \(account.serverName)")

        guard case .audio(let provider, let encryptedFileSource, let streams?) = dependencies.playback else {
            Issue.record("live playback has no stream opener")
            return
        }
        let engine = AVPlaybackEngine(dataProvider: provider, encryptedFileSource: encryptedFileSource,
                                      audioSession: NoAudioSession(), streams: streams, timeInterval: 0.1)
        engine.player.isMuted = true
        let bookRef = MediaRef(.audiobooks, fixture.id)

        // 1. The original, at the default (Wi-Fi: original) quality.
        let original = await dependencies.sources.source(for: bookRef)
        guard case .remote(let track, let originalProfile) = original else {
            Issue.record("expected a remote source, got \(original)")
            return
        }
        #expect(originalProfile == .original)
        try await play(engine, item(track, original, fixture), from: 0, expect: 0, label: "original")
        try await play(engine, item(track, original, fixture), from: 25, expect: 25, label: "original seek 25 s")

        // 2. A transcoded profile: quality High asks for 64 kbps spoken audio.
        try database.setCodable(PlaybackQuality(wifi: .high, cellular: .high), for: .playbackQuality)
        let transcoded = await dependencies.sources.source(for: bookRef)
        guard case .remote(_, let profile) = transcoded else {
            Issue.record("expected a remote source, got \(transcoded)")
            return
        }
        #expect(profile == AudioProfile("64"), "chose \(profile)")
        let live = try await transport.open(track, profile: profile, at: 0)
        #expect(live.isLive, "first request for an uncached transcode should be live")
        try await play(engine, item(track, transcoded, fixture), from: 0, expect: 0, label: "live 64")
        // A seek past what has arrived reopens the live stream at ?t=. (The 64 kbps encode
        // of this short track may finish within a second, so this uses a fresh profile.)
        engine.stop()
        let low = AudioProfile("32")
        let seeked = try await transport.open(track, profile: low, at: 40)
        #expect(seeked.isLive && seeked.startTime == 40 && seeked.url.query?.contains("t=40.000") == true, "\(seeked.url)")
        // What `seek` does outside the received bytes: reload at the target, opened with ?t=.
        try await play(engine, item(track, .remote(track, profile: low), fixture), from: 40, expect: 40, label: "live 32 at ?t=40")

        // The live request started background completion: soon the profile is cached and
        // served with byte ranges and an ETag, like an original.
        let deadline = clock.now + .seconds(90)
        var cached = try await transport.open(track, profile: profile, at: 0)
        while cached.isLive, clock.now < deadline {
            try await Task.sleep(for: .seconds(1))
            cached = try await transport.open(track, profile: profile, at: 0)
        }
        #expect(!cached.isLive, "the 64 kbps representation never became cached")
        let info = try await provider.contentInfo(for: track, profile: profile)
        let head = try await provider.read(track, profile: profile, range: 0..<256)
        let tail = try await provider.read(track, profile: profile, range: (info.length - 64)..<info.length)
        #expect(head.count == 256 && tail.count == 64)
        let ranged = try await transport.send(HTTPRequest(method: .get, scheme: nil, authority: nil,
                                                          path: MediaRoute.path(for: track) + "?profile=64",
                                                          headerFields: [.range: "bytes=10-19"]), body: nil)
        #expect(ranged.response.status.code == 206)
        #expect(ranged.response.headerFields[HTTPField.Name("X-Neptone-Representation-State")!] == "cached")
        #expect(ranged.response.headerFields[.eTag]?.hasPrefix("\"") == true)
        #expect(ranged.serverDate != nil)
        if let body = ranged.body { #expect(try await Data(collecting: body, upTo: 64).count == 10) }
        try await play(engine, item(track, transcoded, fixture), from: 50, expect: 50, label: "cached 64 seek 50 s")
        engine.stop()

        // 3. Download with confirm (server-prepared file), then play it with the server gone.
        let downloads = try #require(dependencies.downloads as? DownloadManager)
        let singleRef = MediaRef(.audiobooks, single.id)
        try await downloads.enqueue(DownloadRequest(ref: singleRef, title: single.title, audioVersion: single.audioVersion, expectedDigest: nil))
        var record = await downloads.downloads().first { $0.ref == singleRef }
        let downloadDeadline = clock.now + .seconds(120)
        while record?.state != .completed, record?.state != .failed, clock.now < downloadDeadline {
            try await Task.sleep(for: .milliseconds(250))
            record = await downloads.downloads().first { $0.ref == singleRef }
        }
        #expect(record?.state == .completed, "download: \(String(describing: record?.state)) \(record?.failureReason ?? "")")
        let list = try await transport.json(ServerDownloadsList.self, .init("GET", "/v1/me/downloads"))
        let downloadID = try #require(list.downloads.first?.id)
        let confirmed = try await transport.json(ServerDownloadsList.Download.self, .init("GET", "/v1/me/downloads/\(downloadID)"))
        #expect(confirmed.files?.allSatisfy { $0.confirmed_at != nil } == true, "download not confirmed on the server")

        await transport.stop() // the server can't be reached through the transport now
        let offline = await dependencies.sources.source(for: singleRef)
        guard case .encryptedFile = offline else {
            Issue.record("expected the downloaded file, got \(offline)")
            return
        }
        try await play(engine, PlaybackItem(ref: singleRef, source: offline, duration: single.duration, title: single.title, artist: "", album: nil, artwork: nil),
                       from: 0, expect: 0, label: "offline download")
        engine.stop()

        // 4. Revocation: the next refresh signs out and erases content and downloads.
        try await TransportIntegrationTests.revoke(deviceID: try #require(await transport.credential()).deviceID)
        await transport.stop()
        #expect(await server.refresh() == false)
        let state = await dependencies.account.state()
        guard case .revoked = state else {
            Issue.record("after revoke: \(state)")
            return
        }
        let erased = clock.now + .seconds(10)
        while await !downloads.downloads().isEmpty, clock.now < erased { try await Task.sleep(for: .milliseconds(100)) }
        #expect(await downloads.downloads().isEmpty)
    }

    /// A book of two files (AAC then MP3) plays as one timeline through the real engine:
    /// the second file is handed over without a reload, then the book downloads as one
    /// server download with every file confirmed, and plays mid-book with the server gone.
    @Test func multiFileBookPlaysAcrossFilesDownloadsAndResumesOffline() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "neptone-live-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let secrets = InMemorySecretStore()
        let database = try AppDatabase.inMemory()
        let transport = Transport(secrets: secrets)
        let dependencies = try AppDependencies.live(database: database, secrets: secrets, transport: transport, downloadsDirectory: scratch)
        let background = Task { await dependencies.runBackgroundServices() }
        defer { background.cancel() }
        let result = try await dependencies.enrollment.enroll(try EnrollmentPayload.parse(try await Testbed.enrollment()), deviceName: "Integration Books")
        try await dependencies.account.signIn(result)
        let server = try #require(dependencies.server)
        #expect(await server.refresh())

        guard case .audio(let provider, let encryptedFileSource, let streams?) = dependencies.playback else {
            Issue.record("live playback has no stream opener")
            return
        }
        let engine = AVPlaybackEngine(dataProvider: provider, encryptedFileSource: encryptedFileSource,
                                      audioSession: NoAudioSession(), streams: streams, timeInterval: 0.1)
        engine.player.isMuted = true
        let session = ListeningSession(dependencies: dependencies, engine: engine)
        await session.libraryModel.start()
        let book = try #require(session.library.first { $0.title == "Fixture Book" })
        #expect(book.isMultiTrack && book.tracks.count == 2, "tracks: \(book.tracks.count)")
        let second = MediaRef(.audiobooks, book.tracks[1].id)

        // Play into the end of the first file and across the boundary.
        session.play(book)
        session.seek(to: book.tracks[1].start - 1.5)
        let handOff = clock.now + .seconds(30)
        while !(engine.currentItem?.ref == second && session.position > book.tracks[1].start + 0.5), clock.now < handOff {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(engine.currentItem?.ref == second, "still on \(String(describing: engine.currentItem?.ref)) at \(session.position)")
        #expect(session.isPlaying)
        print("integration: multi-file hand-off at book position \(String(format: "%.2f", session.position)) s")
        session.pause()
        engine.stop()

        // Download the whole book: one server download, both files confirmed.
        let downloads = try #require(dependencies.downloads as? DownloadManager)
        try await downloads.enqueue(DownloadsModel.request(for: book))
        var record = await downloads.downloads().first { $0.ref == book.ref }
        let deadline = clock.now + .seconds(120)
        while record?.state != .completed, record?.state != .failed, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
            record = await downloads.downloads().first { $0.ref == book.ref }
        }
        #expect(record?.state == .completed, "download: \(String(describing: record?.state)) \(record?.failureReason ?? "")")
        let list = try await transport.json(ServerDownloadsList.self, .init("GET", "/v1/me/downloads"))
        #expect(list.downloads.count == 1)
        let downloadID = try #require(list.downloads.first?.id)
        let confirmed = try await transport.json(ServerDownloadsList.Download.self, .init("GET", "/v1/me/downloads/\(downloadID)"))
        #expect(confirmed.files?.count == 2 && confirmed.files?.allSatisfy { $0.confirmed_at != nil } == true, "files not all confirmed")

        // Offline: resume in the second file from its downloaded copy.
        await transport.stop()
        session.seek(to: book.tracks[1].start + 20)
        session.resume()
        let offline = clock.now + .seconds(30)
        while !(engine.status == .playing && session.position > book.tracks[1].start + 20.5), clock.now < offline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard case .encryptedFile = engine.currentItem?.source else {
            Issue.record("expected the downloaded file, got \(String(describing: engine.currentItem?.source))")
            return
        }
        #expect(engine.currentItem?.ref == second)
        #expect(session.position > book.tracks[1].start + 20.5, "offline playback stuck at \(session.position)")
        engine.stop()
    }

    struct ServerDownloadsList: Decodable {
        struct File: Decodable { var confirmed_at: String? }
        struct Download: Decodable { var id: String; var files: [File]? }
        var downloads: [Download]
    }

    func item(_ ref: MediaRef, _ source: PlayableSource, _ book: Book) -> PlaybackItem {
        PlaybackItem(ref: ref, source: source, duration: book.tracks.first?.duration ?? book.duration, title: book.title, artist: "", album: nil, artwork: nil)
    }

    /// Loads, plays and waits until the clock has advanced 0.5 s past `expect`.
    func play(_ engine: AVPlaybackEngine, _ item: PlaybackItem, from start: TimeInterval, expect: TimeInterval, label: String) async throws {
        let started = clock.now
        engine.load(item, at: start, autoplay: true)
        try await waitForTime(engine, atLeast: expect + 0.5, label: label)
        print("integration: \(label): playing at \(String(format: "%.2f", engine.currentTime)) s after \(clock.now - started)")
        #expect(engine.currentTime < expect + 6, "\(label) landed at \(engine.currentTime)")
    }

    func waitForTime(_ engine: AVPlaybackEngine, atLeast target: TimeInterval, label: String) async throws {
        let deadline = clock.now + .seconds(30)
        while clock.now < deadline {
            if case .failed(let message) = engine.status { throw Testbed.TestbedError(message: "\(label): \(message)") }
            if engine.currentTime >= target, engine.status == .playing { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Testbed.TestbedError(message: "\(label): stuck at \(engine.currentTime) s, \(engine.status)")
    }
}
