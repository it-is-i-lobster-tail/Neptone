import Foundation
import GRDB
import Testing
@testable import Neptone

@MainActor
struct OfflineCreationTests {
    // Model a create that reached the server but whose receipt was lost. Seed
    // remote state without a receipt, as after expiry, then reconnect at day 46.
    @Test func oldAttemptedCreate() async throws {
        let db = try AppDatabase.inMemory()
        let remote = FakeNeptoneServer()
        let app = try #require(AppDependencies.fakeServer(remote, network: ManualNetworkMonitor(.wifi), database: db))
        #expect(await app.server?.refresh() == true)
        let book = MediaRef(.audiobooks, FakeNeptoneServer.bookID)
        try await app.listening.addBookmark(book, at: 7, note: "Review")
        try await db.writer.write { conn in
            var item = try #require(try OutboxEntry.fetchOne(conn))
            item.createdAt = Date(timeIntervalSinceNow: -46 * 86400)
            item.attempts = 1
            try item.update(conn)
        }
        _ = await remote.addBookmark(bookID: book.id, trackID: FakeNeptoneServer.bookTrackID, positionMs: 7000, label: "Review")
        let before = await remote.bookmarkLabels().values.filter { $0 == "Review" }.count
        #expect(before == 1)
        await remote.clearRequests()
        #expect(await app.server?.refresh() == true)
        let after = await remote.bookmarkLabels().values.filter { $0 == "Review" }.count
        let local = try await app.listening.bookmarks().filter { $0.note == "Review" && $0.position == 7 && $0.ref == book }.count
        let posted = await remote.requests.contains { $0.hasPrefix("POST /v1/me/bookmarks") }
        #expect(!posted)
        #expect(after == 1 && local == 1)
        #expect(try db.outboxEntries().isEmpty)
    }

    @Test(arguments: [0, 1, 2])
    func recoveringIdenticalBookmarks(existing: Int) async throws {
        let db = try AppDatabase.inMemory()
        let remote = FakeNeptoneServer()
        let app = try #require(AppDependencies.fakeServer(remote, network: ManualNetworkMonitor(.wifi), database: db))
        #expect(await app.server?.refresh() == true)
        let book = MediaRef(.audiobooks, FakeNeptoneServer.bookID)
        try await app.listening.addBookmark(book, at: 7, note: "Same")
        let local = try #require(try await app.listening.bookmarks().first { $0.note == "Same" })
        try await db.writer.write { conn in
            var item = try #require(try OutboxEntry.fetchOne(conn))
            item.createdAt = Date(timeIntervalSinceNow: -46 * 86400)
            item.attempts = 1
            try item.update(conn)
        }
        for _ in 0..<existing {
            _ = await remote.addBookmark(bookID: book.id, trackID: FakeNeptoneServer.bookTrackID, positionMs: 7000, label: "Same")
        }
        if existing == 1 { try await app.listening.deleteBookmark(local.id) }
        await remote.clearRequests()
        for _ in 0..<2 { _ = await app.server?.refresh() }
        let requests = await remote.requests
        #expect(!requests.contains { $0.hasPrefix("DELETE /v1/me/bookmarks") })
        #expect(requests.filter { $0.hasPrefix("POST /v1/me/bookmarks") }.count == (existing == 0 ? 1 : 0))
        #expect(await remote.bookmarkLabels().values.filter { $0 == "Same" }.count == max(1, existing))
        if existing > 0 {
            let issues = StoreSyncIssuesRepository(database: db)
            let failed = try #require(try await issues.issues().failedChanges.first)
            try await issues.discard(failed)
            #expect(try await app.listening.bookmarks().allSatisfy { $0.id != local.id })
        }
        #expect(try db.outboxEntries().isEmpty)
    }
}
