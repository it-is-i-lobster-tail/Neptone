import Foundation
import GRDB
import Testing
@testable import Neptone

@Suite("Bookmarks")
@MainActor
struct BookmarkTests {
    let server = FakeNeptoneServer()
    let database = try! AppDatabase.inMemory()

    private func connect() async throws -> AppDependencies {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), database: database))
        #expect(await dependencies.server?.refresh() == true)
        return dependencies
    }

    @Test func aBookmarkIsSavedLocallyThenTakesTheServersID() async throws {
        let dependencies = try await connect()
        let book = MediaRef(.audiobooks, FakeNeptoneServer.threeFileBookID)
        try await dependencies.listening.addBookmark(book, at: 14, note: "  The twist  ")
        var marks = try await dependencies.listening.bookmarks()
        #expect(marks.count == 1 && marks[0].note == "The twist" && !marks[0].isSynced)

        #expect(await dependencies.server?.refresh() == true)
        marks = try await dependencies.listening.bookmarks()
        #expect(marks.count == 1, "the feed's copy and the receipt don't duplicate it")
        let mark = try #require(marks.first)
        #expect(mark.isSynced && mark.position == 14 && mark.ref == book)
        #expect(await server.bookmarkLabels()[mark.id] == "The twist")
    }

    @Test func aServerWhoseFeedLacksBookmarksIsListed() async throws {
        let legacy = FakeNeptoneServer(spokenInFeed: false)
        let id = await legacy.addBookmark(bookID: FakeNeptoneServer.bookID, trackID: FakeNeptoneServer.bookTrackID, positionMs: 7_000, label: "Other device")
        let dependencies = try #require(AppDependencies.fakeServer(legacy, network: ManualNetworkMonitor(.wifi), database: database))
        #expect(await dependencies.server?.refresh() == true)
        let mark = try #require(try await dependencies.listening.bookmarks().first)
        #expect(mark.id == id && mark.position == 7 && mark.note == "Other device", "from GET /me/bookmarks")
    }

    @Test func episodeBookmarksWork() async throws {
        let dependencies = try await connect()
        let episode = try #require(try await dependencies.podcasts.episodes().first)
        try await dependencies.listening.addBookmark(MediaRef(.podcasts, episode.id), at: 5, note: "")
        #expect(await dependencies.server?.refresh() == true)
        let mark = try #require(try await dependencies.listening.bookmarks().first)
        #expect(mark.isSynced && mark.kind == .podcasts && mark.position == 5)
    }

    @Test func deletingRemovesItFromTheServer() async throws {
        let dependencies = try await connect()
        try await dependencies.listening.addBookmark(MediaRef(.audiobooks, FakeNeptoneServer.bookID), at: 3, note: "x")
        #expect(await dependencies.server?.refresh() == true)
        let mark = try #require(try await dependencies.listening.bookmarks().first)
        try await dependencies.listening.deleteBookmark(mark.id)
        #expect(try await dependencies.listening.bookmarks().isEmpty)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.bookmarkLabels().isEmpty)
        #expect(try await dependencies.listening.bookmarks().isEmpty)
    }

    @Test func aBookmarkDeletedBeforeItWasSentNeverReachesTheServer() async throws {
        let dependencies = try await connect()
        try await dependencies.listening.addBookmark(MediaRef(.audiobooks, FakeNeptoneServer.bookID), at: 3, note: "x")
        let mark = try #require(try await dependencies.listening.bookmarks().first)
        try await dependencies.listening.deleteBookmark(mark.id)
        #expect(try await database.writer.read { db in try OutboxEntry.fetchCount(db) } == 0)
        await server.clearRequests()
        #expect(await dependencies.server?.refresh() == true)
        #expect(!(await server.requests.contains { $0.hasPrefix("POST /v1/me/bookmarks") }))
    }

    @Test func aDeleteQueuedWhileTheCreateWasInFlightFollowsItToTheServersID() async throws {
        let dependencies = try await connect()
        try await dependencies.listening.addBookmark(MediaRef(.audiobooks, FakeNeptoneServer.bookID), at: 3, note: "x")
        let mark = try #require(try await dependencies.listening.bookmarks().first)
        // The create was attempted (its response lost): the delete must wait behind it.
        try await database.writer.write { db in try db.execute(sql: "UPDATE outbox SET attempts = 1") }
        try await dependencies.listening.deleteBookmark(mark.id)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.bookmarkLabels().isEmpty)
        #expect(try await dependencies.listening.bookmarks().isEmpty)
    }

    @Test func bookmarksMadeElsewhereArriveThroughTheFeed() async throws {
        let dependencies = try await connect()
        await server.addBookmark(bookID: FakeNeptoneServer.threeFileBookID, trackID: FakeNeptoneServer.threeFileTrackIDs[2], positionMs: 1_500, label: "Elsewhere")
        #expect(await dependencies.server?.refresh() == true)
        let mark = try #require(try await dependencies.listening.bookmarks().first)
        #expect(mark.note == "Elsewhere" && mark.position == 21.5, "track start + offset on the book's timeline")
    }
}
