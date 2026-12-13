import Foundation
import Testing
@testable import Neptone

/// A book of several files plays and downloads as one book: the fake server's "Three File
/// Book" has three 10 s files, with "Crossing" running from 6 s in the first file to 4 s into
/// the second and "Middle" from there through the third.
@Suite("Multi-track books")
@MainActor
struct MultiTrackBookTests {
    let server = FakeNeptoneServer()
    let network = ManualNetworkMonitor(.wifi)
    let engine = SimulatedPlaybackEngine(autoTick: false)
    let trackRefs = FakeNeptoneServer.threeFileTrackIDs.map { MediaRef(.audiobooks, $0) }

    private func connect() async throws -> (AppDependencies, ListeningSession, MediaItem) {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: network))
        let synced = await dependencies.server?.refresh()
        #expect(synced == true)
        let session = ListeningSession(dependencies: dependencies, engine: engine)
        await session.libraryModel.start()
        let book = try #require(session.library.first { $0.id == FakeNeptoneServer.threeFileBookID })
        return (dependencies, session, book)
    }

    private func waitForTrack(_ index: Int) async -> Bool {
        await waitUntil { engine.currentItem?.ref == trackRefs[index] }
    }

    @Test func theBookIsOneTimelineOverThreeFiles() async throws {
        let (_, _, book) = try await connect()
        #expect(book.isMultiTrack)
        #expect(book.tracks.map(\.id) == FakeNeptoneServer.threeFileTrackIDs)
        #expect(book.tracks.map(\.start) == [0, 10, 20])
        #expect(book.duration == 30)
        #expect(book.chapters.map(\.title) == ["Opening", "Crossing", "Middle"])
        #expect(book.chapters.map(\.start) == [0, 6, 14])
    }

    @Test func filesHandOffGaplesslyWithOneContinuousPosition() async throws {
        let (_, session, book) = try await connect()
        session.play(book)
        #expect(await waitForTrack(0))
        #expect(await waitUntil { engine.preparedNext?.ref == trackRefs[1] }, "the next file is prepared for a gapless hand-off")

        engine.advance(by: 10)
        #expect(engine.currentItem?.ref == trackRefs[1])
        #expect(session.position == 10)
        #expect(session.isPlaying)
        #expect(session.currentChapter?.title == "Crossing", "the chapter carries on into the second file")

        engine.advance(by: 5)
        #expect(session.position == 15)
        #expect(session.currentChapter?.title == "Middle")
        #expect(await waitUntil { engine.preparedNext?.ref == trackRefs[2] })

        engine.advance(by: 5)
        engine.advance(by: 10)
        #expect(session.position == 30)
        #expect(!session.isPlaying, "the book ends after its last file")
        #expect(engine.preparedNext == nil)
        #expect(session.libraryModel.progress[book.ref]?.isFinished == true)
    }

    @Test func seekingAndChapterNavigationCrossFiles() async throws {
        let (_, session, book) = try await connect()
        session.play(book)
        #expect(await waitForTrack(0))

        session.seek(to: 25)
        #expect(await waitForTrack(2))
        #expect(engine.currentTime == 5)
        #expect(session.position == 25)

        session.skipToPreviousChapter()
        #expect(await waitForTrack(1), "Middle starts 4 s into the second file")
        #expect(engine.currentTime == 4)
        #expect(session.position == 14)

        session.skipToPreviousChapter()
        #expect(await waitForTrack(0), "within 3 s of a chapter start goes to the one before")
        #expect(engine.currentTime == 6)

        session.skipToNextChapter()
        #expect(await waitForTrack(1))
        #expect(session.currentChapter?.title == "Middle")

        session.seek(to: 15)
        #expect(engine.currentItem?.ref == trackRefs[1], "a seek inside the current file doesn't reload it")
        #expect(engine.currentTime == 5)
    }

    @Test func endOfChapterSleepTimerStopsAcrossAFileBoundary() async throws {
        let (_, session, book) = try await connect()
        session.play(book)
        #expect(await waitForTrack(0))
        session.seek(to: 7)
        session.setSleepTimer(.endOfChapter)
        #expect(await waitUntil { engine.preparedNext?.ref == trackRefs[1] })

        engine.advance(by: 3)
        #expect(engine.currentItem?.ref == trackRefs[1])
        #expect(session.isPlaying, "crossing into the next file isn't the end of the chapter")
        #expect(session.sleepTimer == .endOfChapter)

        engine.advance(by: 4)
        #expect(!session.isPlaying)
        #expect(session.sleepTimer == nil)
        #expect(session.position == 14)
    }

    @Test func speedCarriesAcrossFiles() async throws {
        let (_, session, book) = try await connect()
        session.play(book)
        #expect(await waitForTrack(0))
        session.setPlaybackRate(2)
        #expect(await waitUntil { engine.preparedNext?.ref == trackRefs[1] })
        engine.advance(by: 4)
        #expect(session.position == 8, "4 s at 2× is 8 s of the book")
        engine.advance(by: 1)
        engine.advance(by: 1)
        #expect(engine.currentItem?.ref == trackRefs[1])
        #expect(session.position == 12)
        #expect(engine.rate == 2)
        session.seek(to: 22)
        #expect(await waitForTrack(2))
        #expect(engine.rate == 2)
    }

    @Test func lockScreenShowsTheBookAndItsChapter() async throws {
        let (_, session, book) = try await connect()
        session.play(book)
        #expect(await waitForTrack(0))
        session.seek(to: 16)
        #expect(await waitForTrack(1))
        let snapshot = try #require(session.nowPlaying)
        #expect(snapshot.title == "Three File Book")
        #expect(snapshot.duration == 30)
        #expect(snapshot.position == 16)
        #expect(snapshot.chapter == "Middle")
        #expect(snapshot.isSpokenAudio)
    }

    @Test func positionIsSavedOnTheBookAndSentAsFileAndOffset() async throws {
        let (dependencies, session, book) = try await connect()
        session.play(book)
        #expect(await waitForTrack(0))
        session.seek(to: 15)
        session.pause()
        #expect(await waitUntil { session.libraryModel.progress[book.ref]?.position == 15 })

        _ = await dependencies.server?.refresh()
        let saved = try #require(await server.savedBookProgress(book.id))
        #expect(saved.trackID == FakeNeptoneServer.threeFileTrackIDs[1])
        #expect(saved.positionMs == 5_000)
    }

    @Test func downloadFetchesVerifiesAndConfirmsEveryFile() async throws {
        let (dependencies, _, book) = try await connect()
        let downloads = try #require(dependencies.downloads as? DownloadManager)
        try await downloads.enqueue(DownloadsModel.request(for: book))

        #expect(await waitFor { await downloads.downloads().first?.state == .completed })
        let records = await downloads.downloads()
        #expect(records.map(\.ref) == [book.ref], "the book is listed once, not per file")
        var total: Int64 = 0
        for ref in trackRefs {
            let part = try #require(await downloads.downloadRecord(ref))
            #expect(part.state == .completed)
            let expected = try #require(await server.audioBytes(ref.id))
            #expect(part.expectedDigest == ContentDigest.sha256(expected))
            total += Int64(expected.count)
        }
        #expect(records.first?.totalBytes == total)
        #expect(await waitFor { await server.confirmedFiles() == Set(FakeNeptoneServer.threeFileTrackIDs) })
        #expect(await server.downloadRequests() == ["book:\(book.id)"], "one server download for the whole book")
    }

    @Test func aBookMissingAFileIsNotOfflineReady() async throws {
        await server.failDownloadFile(itemID: FakeNeptoneServer.threeFileTrackIDs[2])
        let (dependencies, _, book) = try await connect()
        let downloads = try #require(dependencies.downloads as? DownloadManager)
        try await downloads.enqueue(DownloadsModel.request(for: book))

        #expect(await waitFor { await downloads.downloads().first?.state == .failed })
        #expect(await downloads.downloadRecord(trackRefs[0])?.state == .completed)
        #expect(await downloads.downloadRecord(trackRefs[1])?.state == .completed)
        #expect(await downloads.downloadRecord(trackRefs[2])?.state == .failed)
        #expect(await downloads.playableFile(for: book.ref) == nil)
        #expect(await downloads.playableFile(for: trackRefs[2]) == nil)
        #expect(await downloads.downloads().first?.failureReason == ServerDownloadError.failed(nil).reason)
    }

    @Test func resumesMidBookOfflineFromDownloadedFiles() async throws {
        let (dependencies, session, book) = try await connect()
        let downloads = try #require(dependencies.downloads as? DownloadManager)
        try await downloads.enqueue(DownloadsModel.request(for: book))
        #expect(await waitFor { await downloads.downloads().first?.state == .completed })

        network.set(.offline)
        await server.set(unreachable: true)
        session.play(book)
        #expect(await waitForTrack(0))
        session.seek(to: 23)
        #expect(await waitForTrack(2))
        #expect(engine.currentTime == 3)
        guard case .encryptedFile = engine.currentItem?.source else {
            Issue.record("expected the downloaded file, got \(String(describing: engine.currentItem?.source))")
            return
        }
        #expect(await waitUntil { engine.preparedNext == nil })
        session.seek(to: 12)
        #expect(await waitForTrack(1))
        guard case .encryptedFile = engine.currentItem?.source else {
            Issue.record("expected the downloaded file for the second part")
            return
        }
    }

    @Test func removingTheBookRemovesEveryFileAndTheServerRequest() async throws {
        let (dependencies, _, book) = try await connect()
        let downloads = try #require(dependencies.downloads as? DownloadManager)
        try await downloads.enqueue(DownloadsModel.request(for: book))
        #expect(await waitFor { await downloads.downloads().first?.state == .completed })

        await downloads.cancel(book.ref)

        #expect(await downloads.downloads().isEmpty)
        for ref in trackRefs { #expect(await downloads.downloadRecord(ref) == nil) }
        let files = try FileManager.default.contentsOfDirectory(at: await downloads.directory, includingPropertiesForKeys: nil)
        #expect(files.isEmpty)
        #expect(await waitFor { await server.downloadCount() == 0 })
    }

    private func waitFor(timeout: Duration = .seconds(10), _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}
