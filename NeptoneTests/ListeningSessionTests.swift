import Foundation
import Testing
@testable import Neptone

/// Session state transitions on the simulated engine, driven by a manual clock.
@Suite("Listening session")
@MainActor
struct ListeningSessionTests {
    let dependencies = AppDependencies.mock()
    let engine = SimulatedPlaybackEngine(autoTick: false)

    func makeSession(showPlayer: @escaping () -> Void = {}) async -> ListeningSession {
        let session = ListeningSession(dependencies: dependencies, engine: engine, showPlayer: showPlayer)
        await session.libraryModel.start()
        return session
    }

    func item(_ id: String, in session: ListeningSession) -> MediaItem {
        session.library.first { $0.id == id }!
    }

    /// Waits until the engine plays `item` (for a multi-track book, any of its files).
    func waitForEngine(_ item: MediaItem) async {
        _ = await waitUntil { engine.currentItem?.ref == item.ref || item.tracks.contains { MediaRef(item.kind, $0.id) == engine.currentItem?.ref } }
    }

    @Test func libraryComesFromRepositories() async {
        let session = await makeSession()
        #expect(session.library.filter { $0.kind == .music }.count == MockCatalog.tracks.count)
        #expect(session.library.filter { $0.kind == .podcasts }.count == MockCatalog.episodes.count)
        #expect(session.library.filter { $0.kind == .audiobooks }.count == MockCatalog.books.count)
        #expect(session.playlists.count == MockCatalog.playlists.count)
        #expect(session.recentChannels.first == "Signals After Sundown")
        #expect(session.audiobookToResume?.id == MockCatalog.nightOrchardID)
    }

    @Test func playResumesSavedPositionAndOpensPlayer() async throws {
        var opened = 0
        let session = await makeSession { opened += 1 }
        let book = item(MockCatalog.nightOrchardID, in: session)
        session.play(book)
        await waitForEngine(book)

        #expect(opened == 1)
        #expect(session.isPlaying)
        #expect(session.position == 9_240)
        let (index, offset) = try #require(book.trackPosition(at: 9_240))
        #expect(engine.currentItem?.ref == MediaRef(.audiobooks, book.tracks[index].id), "a multi-file book plays the file holding the position")
        #expect(engine.currentTime == offset)
        #expect(session.currentChapter?.title == "Light in the Orchard")
    }

    @Test func clockAdvancesPositionScaledByRate() async {
        let session = await makeSession()
        let episode = item("ep_star-map", in: session)
        session.play(episode)
        await waitForEngine(episode)
        session.setPlaybackRate(2)
        engine.advance(by: 10)
        #expect(session.position == 20)
        session.setPlaybackRate(9)
        #expect(session.playbackRate == 3)
    }

    @Test func pauseAndResume() async {
        let session = await makeSession()
        let song = item("tr_river-road", in: session)
        session.playSong(song, queue: [])
        await waitForEngine(song)
        session.togglePlayback()
        #expect(!session.isPlaying)
        #expect(engine.status == .paused)
        engine.advance(by: 5)
        #expect(session.position == 0, "a paused engine doesn't move")
        session.togglePlayback()
        #expect(session.isPlaying)
        #expect(engine.status == .playing)
    }

    @Test func songsAdvanceGaplesslyThroughTheQueue() async {
        let session = await makeSession()
        let album = session.library.filter { $0.collectionTitle == "Field Notes" }.sorted { $0.number < $1.number }
        session.playSong(album[0], queue: Array(album.dropFirst()))
        await waitForEngine(album[0])
        _ = await waitUntil { engine.preparedNext?.ref == album[1].ref }

        engine.advance(by: album[0].duration)

        #expect(session.currentItem?.id == album[1].id)
        #expect(session.position == 0)
        #expect(session.queue.first?.id == album[2].id)
        #expect(session.isPlaying)
        _ = await waitUntil { engine.preparedNext?.ref == album[2].ref }
        #expect(engine.preparedNext?.ref == album[2].ref)
        #expect(session.progress(for: album[0]) == 1)
    }

    @Test func spokenAudioIsNeverPreparedGaplessly() async {
        let session = await makeSession()
        let episodes = session.library.filter { $0.creator == "Room Tone" }
        session.play(episodes[0], queue: Array(episodes.dropFirst()))
        await waitForEngine(episodes[0])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(engine.preparedNext == nil)

        engine.advance(by: episodes[0].duration)
        await waitForEngine(episodes[1])
        #expect(session.currentItem?.id == episodes[1].id)
        #expect(session.isPlaying)
    }

    @Test func finishingTheLastItemStops() async {
        let reporterRepository = MockListeningStateRepository(empty: true)
        let session = ListeningSession(dependencies: dependencies, engine: engine,
                                       reporter: ProgressReporter(repository: reporterRepository))
        await session.libraryModel.start()
        let episode = item("ep_star-map", in: session)
        session.play(episode)
        await waitForEngine(episode)
        engine.advance(by: episode.duration + 5)

        #expect(!session.isPlaying)
        #expect(session.position == episode.duration)
        _ = await waitUntil { false } // let chained writes land
        let saved = await reporterRepository.allProgress()[episode.ref]
        #expect(saved?.isFinished == true)
    }

    @Test func previousReturnsToHistoryAndRequeuesCurrent() async {
        let session = await makeSession()
        let album = session.library.filter { $0.collectionTitle == "Rooms for Weather" }.sorted { $0.number < $1.number }
        session.playSong(album[0], queue: Array(album.dropFirst()))
        session.playNext()
        #expect(session.currentItem?.id == album[1].id)
        session.playPrevious()
        #expect(session.currentItem?.id == album[0].id)
        #expect(session.queue.first?.id == album[1].id)
        // With no history, previous restarts the item.
        session.seek(to: 40)
        session.playPrevious()
        #expect(session.position == 0)
    }

    @Test func chapterNavigation() async {
        let session = await makeSession()
        let book = item(MockCatalog.glassGardenID, in: session)
        session.play(book)
        await waitForEngine(book)
        session.skipToNextChapter()
        #expect(session.currentChapter?.title == "The Rain House")
        session.skipToNextChapter()
        #expect(session.position == 6_430)
        session.seek(to: 6_431)
        session.skipToPreviousChapter()
        #expect(session.currentChapter?.title == "The Rain House", "within 3 s of a chapter start, go back one")
        session.seek(to: 3_000)
        session.skipToPreviousChapter()
        #expect(session.position == 2_850, "later in a chapter, restart it")
    }

    @Test func restrictedQueueOnlyAcceptsItsKind() async {
        let session = await makeSession()
        let songs = session.library.filter { $0.kind == .music }
        let episode = item("ep_star-map", in: session)
        session.play(songs[0], queue: Array(songs.prefix(3)), queueKind: .music)
        #expect(!session.canEnqueue(episode))
        #expect(session.canQueueSong(songs[10]))
        session.queueSong(songs[10], next: true)
        #expect(session.queue.first?.id == songs[10].id)
    }

    @Test func remoteInterruptionsPauseAndResume() async {
        let session = await makeSession()
        let integration = SystemPlaybackIntegration(session: session, artwork: DemoArtworkResolver())
        let song = item("tr_blue-hour", in: session)
        session.playSong(song, queue: [])
        await waitForEngine(song)

        integration.handle(.interruptionBegan)
        #expect(!session.isPlaying)
        integration.handle(.interruptionEnded(shouldResume: true))
        #expect(session.isPlaying)
        integration.handle(.outputDeviceLost)
        #expect(!session.isPlaying)
        integration.handle(.interruptionBegan)
        integration.handle(.interruptionEnded(shouldResume: true))
        #expect(!session.isPlaying, "don't resume what wasn't playing before the interruption")
    }

    @Test func sleepTimerCountsListeningTimeAtTheCurrentSpeed() async {
        let session = await makeSession()
        let episode = item("ep_star-map", in: session)
        session.play(episode)
        await waitForEngine(episode)
        session.setSleepTimer(.minutes(5))
        #expect(session.sleepRemaining == 300)
        engine.advance(by: 120)
        #expect(session.sleepRemaining == 180)
        session.pause()
        engine.advance(by: 600)
        #expect(session.sleepRemaining == 180, "paused time doesn't count")
        session.resume()
        session.setPlaybackRate(2)
        engine.advance(by: 100) // 200 s of audio in 100 s
        #expect(session.sleepRemaining == 80)
        engine.advance(by: 90)
        #expect(!session.isPlaying)
        #expect(session.sleepTimer == nil)
    }

    @Test func sleepTimerEndOfChapterStopsAtTheBoundary() async {
        let session = await makeSession()
        let book = item(MockCatalog.nightOrchardID, in: session)
        session.play(book)
        await waitForEngine(book)
        session.setSleepTimer(.endOfChapter)
        engine.advance(by: 11_220 - 9_240 + 30)
        #expect(!session.isPlaying)
        #expect(session.position == 11_220, "parked at the start of the next chapter")
        #expect(session.currentChapter?.title == "The First Frost")
    }

    @Test func sleepTimerEndOfItemDoesNotContinue() async {
        let session = await makeSession()
        let episodes = session.library.filter { $0.creator == "Room Tone" }
        session.play(episodes[0], queue: Array(episodes.dropFirst()))
        await waitForEngine(episodes[0])
        session.setSleepTimer(.endOfItem)
        engine.advance(by: episodes[0].duration + 1)
        #expect(!session.isPlaying)
        #expect(session.currentItem?.id == episodes[0].id)
        #expect(session.sleepTimer == nil)
    }

    @Test func cancellingTheSleepTimer() async {
        let session = await makeSession()
        let episode = item("ep_star-map", in: session)
        session.play(episode)
        await waitForEngine(episode)
        session.setSleepTimer(.minutes(5))
        session.setSleepTimer(nil)
        engine.advance(by: 400)
        #expect(session.isPlaying)
    }

    @Test func addingToPlaylistGoesThroughTheRepository() async {
        let session = await makeSession()
        let song = item("tr_album-19-track-7", in: session)
        session.add(song, toPlaylist: MockCatalog.lanternRadioPlaylistID)
        #expect(session.playlists.first { $0.id == MockCatalog.lanternRadioPlaylistID }?.items.last?.id == song.id)
        _ = await waitUntil(timeout: .milliseconds(200)) { false }
        let stored = try? await dependencies.music.playlists().first { $0.id == MockCatalog.lanternRadioPlaylistID }
        #expect(stored?.trackIDs.last == song.id)
    }
}

@Suite("Progress reporter")
@MainActor
struct ProgressReporterTests {
    @Test func throttlesPeriodicWritesButNotForcedOnes() async {
        let repository = MockListeningStateRepository(empty: true)
        let clock = ManualWallClock()
        let reporter = ProgressReporter(repository: repository, interval: 10, now: { clock.now() })
        let ref = MediaRef(.audiobooks, "bk_1")

        reporter.record(ref, position: 1, duration: 100, force: false)
        clock.advance(by: 3)
        reporter.record(ref, position: 4, duration: 100, force: false)
        await reporter.flush()
        #expect(await repository.allProgress()[ref]?.position == 1)

        clock.advance(by: 1)
        reporter.record(ref, position: 5, duration: 100, force: true)
        await reporter.flush()
        #expect(await repository.allProgress()[ref]?.position == 5)

        clock.advance(by: 10)
        reporter.record(ref, position: 100, duration: 100, force: false)
        await reporter.flush()
        #expect(await repository.allProgress()[ref]?.isFinished == true)
    }

    @Test func onlySpokenAudioIsQueuedForSync() async throws {
        let database = try AppDatabase.inMemory()
        let reporter = ProgressReporter(repository: StoreListeningStateRepository(database: database))
        reporter.record(MediaRef(.music, "tr_1"), position: 30, duration: 200, force: true)
        reporter.record(MediaRef(.podcasts, "ep_1"), position: 30, duration: 200, force: true)
        await reporter.flush()
        #expect(try database.outboxEntries().map(\.coalesceKey) == ["progress:podcasts/ep_1"])
    }
}
