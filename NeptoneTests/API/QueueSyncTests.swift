import Foundation
import GRDB
import Testing
@testable import Neptone

/// Podcast Up Next (the server's episode queue) and the music queue, end to end against the
/// fake NeptoneD.
@Suite("Up Next and queue sync")
@MainActor
struct QueueSyncTests {
    let server = FakeNeptoneServer()
    let database = try! AppDatabase.inMemory()
    let engine = SimulatedPlaybackEngine(autoTick: false)
    let episodes = FakeNeptoneServer.episodeIDs

    private func connect() async throws -> (AppDependencies, ListeningSession) {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), database: database))
        #expect(await dependencies.server?.refresh() == true)
        let session = ListeningSession(dependencies: dependencies, engine: engine)
        await session.libraryModel.start()
        return (dependencies, session)
    }

    @Test func anotherDevicesUpNextIsAppliedLocally() async throws {
        let (dependencies, session) = try await connect()
        await server.setEpisodeQueue([episodes[1], episodes[0]])
        #expect(await dependencies.server?.refresh() == true)

        #expect(try await dependencies.listening.upNext() == [episodes[1], episodes[0]], "the order, not just the revision")
        #expect(await waitUntil { session.upNextItems.map(\.id) == [episodes[1], episodes[0]] })
        let revision = try database.value(for: .episodeQueueRevision)
        #expect(revision != nil)
    }

    @Test func playNextAndAddToUpNextReachTheServer() async throws {
        let (dependencies, session) = try await connect()
        let items = session.library.filter { $0.kind == .podcasts }
        let first = try #require(items.first { $0.id == episodes[0] })
        let second = try #require(items.first { $0.id == episodes[1] })
        session.queueEpisode(first, next: false)
        session.queueEpisode(second, next: true)
        #expect(session.upNextItems.map(\.id) == [episodes[1], episodes[0]])
        _ = await waitUntil { (try? database.writer.read { db in try OutboxEntry.fetchCount(db) }) == 1 }

        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.episodeQueueIDs() == [episodes[1], episodes[0]])

        session.moveUpNext(from: [1], to: 0)
        session.removeFromUpNext(second)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.episodeQueueIDs() == [episodes[0]])
    }

    @Test func playingAnEpisodeConsumesUpNext() async throws {
        let (dependencies, session) = try await connect()
        await server.setEpisodeQueue([episodes[0], episodes[1]])
        #expect(await dependencies.server?.refresh() == true)
        _ = await waitUntil { session.upNextItems.count == 2 }

        let first = try #require(session.upNextItems.first)
        session.play(first)
        #expect(session.queue.map(\.id) == [episodes[1]], "plays on into the rest of Up Next")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.episodeQueueIDs() == [episodes[1]], "the playing episode left the server's queue")

        // Another device puts the first one back at the end: the playback queue follows.
        await server.setEpisodeQueue([episodes[1], episodes[0]])
        #expect(await dependencies.server?.refresh() == true)
        #expect(await waitUntil { session.queue.map(\.id) == [episodes[1]] }, "the playing episode isn't queued behind itself")
    }

    @Test func aStaleQueueRevisionIsRetriedAndThisDevicesChangeWins() async throws {
        let (dependencies, session) = try await connect()
        await server.setEpisodeQueue([episodes[0]])
        #expect(await dependencies.server?.refresh() == true)
        _ = await waitUntil { session.upNextItems.count == 1 }

        // Another device writes after we last synced; our edit is based on the older revision.
        await server.setEpisodeQueue([episodes[0], episodes[1]])
        let second = try #require(session.library.first { $0.id == episodes[1] })
        session.queueEpisode(second, next: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.episodeQueueIDs() == [episodes[1], episodes[0]])
        let issues = try await StoreSyncIssuesRepository(database: database).issues()
        #expect(issues.failedChanges.isEmpty && issues.pendingCount == 0)
    }

    @Test func theMusicQueueIsReplacedOnTheServer() async throws {
        let (dependencies, session) = try await connect()
        let songs = session.library.filter { $0.kind == .music }.sorted { $0.number < $1.number }
        #expect(songs.count >= 3)
        session.playSong(songs[0], queue: Array(songs.dropFirst()))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.musicQueueTrackIDs() == songs.map(\.id))

        session.removeFromQueue(at: [0])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.musicQueueTrackIDs() == [songs[0].id] + songs.dropFirst(2).map(\.id))
    }

    @Test func markingPlayedAndUnfollowingSync() async throws {
        await server.follow(FakeNeptoneServer.showID)
        let (dependencies, session) = try await connect()
        await session.libraryModel.refreshHome(force: true)
        #expect(session.libraryModel.inboxIDs?.isEmpty == false, "the server's inbox")
        let episode = try #require(session.libraryModel.newEpisodes.first)

        session.libraryModel.setPlayed(episode, true)
        #expect(!session.libraryModel.newEpisodes.contains { $0.id == episode.id }, "leaves New Episodes at once")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await dependencies.server?.refresh() == true)
        #expect(try await dependencies.podcasts.episodes().first { $0.id == episode.id }?.isNew == false)
        await session.libraryModel.refreshHome(force: true)
        #expect(session.libraryModel.inboxIDs?.contains(episode.id) == false)

        session.libraryModel.setFollowing(FakeNeptoneServer.showID, false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await dependencies.server?.refresh() == true)
        #expect(try await dependencies.podcasts.shows().first?.isFollowed == false)
    }

    private func poll(timeout: Duration = .seconds(5), _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    @Test func localChangesArePushedPromptlyWithoutAWaitForTheNextRefresh() async throws {
        await server.follow(FakeNeptoneServer.showID)
        let (dependencies, session) = try await connect()
        let server = try #require(dependencies.server)
        let loop = Task { await server.run() } // refreshes once, then every 15 minutes
        defer { loop.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        await self.server.clearRequests()

        let episode = try #require(session.library.first { $0.id == episodes[0] })
        session.libraryModel.setPlayed(episode, true)
        let fake = self.server
        let id = episodes[0]
        #expect(await poll { await fake.isRead(id) }, "pushed without a refresh")
        session.libraryModel.setFollowing(FakeNeptoneServer.showID, false)
        #expect(await poll { await !fake.isFollowing(FakeNeptoneServer.showID) }, "a second change after the outbox emptied")
        #expect(!(await self.server.requests).contains("GET /v1/me"), "a push, not a full refresh")
    }

    @Test func markingFinishedRemovesFromContinueListening() async throws {
        await server.setBookProgress(FakeNeptoneServer.bookID, trackID: FakeNeptoneServer.bookTrackID, positionMs: 3_000)
        let (dependencies, session) = try await connect()
        let book = try #require(session.library.first { $0.id == FakeNeptoneServer.bookID })
        #expect(session.isInProgress(book))
        session.markFinished(book)
        #expect(!session.isInProgress(book))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.continueBookIDs().contains(FakeNeptoneServer.bookID) == false)
    }
}
