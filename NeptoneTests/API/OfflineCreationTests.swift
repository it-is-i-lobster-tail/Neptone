import Foundation
import GRDB
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Neptone

/// Exercise the generated durable operations with the stateful fake's replay
/// journal. Lose the first response after the server committed the request.
private actor LostReceiptServer: AuthenticatedHTTP {
    let server = FakeNeptoneServer()
    private(set) var paths: [String] = []
    private(set) var keys: [String] = []
    private var refusal: Int?

    func refuse(_ status: Int?) { refusal = status }

    func send(_ request: HTTPRequest, body: HTTPBody?) async throws -> AuthenticatedHTTPResponse {
        var request = request
        let path = request.path ?? ""
        if path == "/v1/me" {
            var result = try await server.send(request, body: body)
            result.response.headerFields[HTTPField.Name("Neptone-Durable-Creates")!] = "1"
            return result
        }
        if request.method == .post {
            paths.append(path)
            keys.append(request.headerFields[HTTPField.Name("Idempotency-Key")!] ?? "")
            if let status = refusal {
                var response = HTTPResponse(status: .init(code: status))
                response.headerFields[.contentType] = "application/json"
                let code = status == 410 ? "creation_deleted" : "not_found"
                return AuthenticatedHTTPResponse(response: response, body: HTTPBody(Data("{\"code\":\"\(code)\",\"request_id\":\"req\"}".utf8)))
            }
            request.path = path.replacingOccurrences(of: "/durable/", with: "/")
        }
        let result = try await server.send(request, body: body)
        if request.method == .post, paths.count == 1, result.response.status.code == 201 {
            throw AuthenticatedHTTPError.network("lost response")
        }
        return result
    }
}

struct OfflineCreationTests {
    @Test(arguments: [0, 1, 2])
    func expiredLegacyBookmarksAreNeverMatchedOrResent(existing: Int) async throws {
        let old = try AppDatabase.inMemory(migratingUpTo: "v8-outbox-drain")
        let remote = FakeNeptoneServer()
        let repo = StoreListeningStateRepository(database: old)
        let book = MediaRef(.audiobooks, FakeNeptoneServer.bookID)
        try await repo.addBookmark(book, at: 7, note: "Same")
        let local = try #require(try await repo.bookmarks().first)
        try await old.writer.write { conn in
            var item = try #require(try OutboxEntry.fetchOne(conn))
            item.createdAt = Date(timeIntervalSinceNow: -46 * 86400)
            item.attempts = 1
            try item.update(conn)
        }
        for _ in 0..<existing {
            _ = await remote.addBookmark(bookID: book.id, trackID: FakeNeptoneServer.bookTrackID, positionMs: 7000, label: "Same")
        }
        if existing == 1 { try await repo.deleteBookmark(local.id) }
        let db = try AppDatabase(old.writer)
        let issues = StoreSyncIssuesRepository(database: db)
        let engine = SyncEngine(database: db, remote: LiveRemoteAPI(http: remote, catalog: StoreCatalogLookup(database: db)))
        #expect(await engine.push().failed == 1)
        let failed = try #require(try await issues.issues().failedChanges.first)
        #expect(!failed.canRetry)
        try await issues.retry(failed)
        #expect(await engine.push().sent == 0)
        #expect(await remote.requests.isEmpty)
        #expect(await remote.bookmarkLabels().count == existing)
        try await issues.discard(failed)
        #expect(try await repo.bookmarks().isEmpty)
        #expect(try db.outboxEntries().isEmpty)
    }

    private func engine(_ db: AppDatabase, _ http: LostReceiptServer) -> SyncEngine {
        SyncEngine(database: db, remote: LiveRemoteAPI(http: http, catalog: StoreCatalogLookup(database: db)))
    }

    @Test(arguments: [true, false])
    func lostReceiptSurvivesDiskReopenAndQueuedDelete(bookmark: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let http = LostReceiptServer()
        let db = try AppDatabase.openShared(directory: directory)
        let me = try await AccountAPI(http: http).me()
        #expect(me.account.durableCreates == true)
        try db.setCodable(me.account, for: .account)
        let original = engine(db, http)
        _ = try await original.pull()
        let local: String
        let twin: String
        if bookmark {
            let repo = StoreListeningStateRepository(database: db)
            let ref = MediaRef(.audiobooks, FakeNeptoneServer.bookID)
            try await repo.addBookmark(ref, at: 7, note: "Same")
            local = try #require(try await repo.bookmarks().first?.id)
            twin = await http.server.addBookmark(bookID: ref.id, trackID: FakeNeptoneServer.bookTrackID, positionMs: 7000, label: "Same")
            #expect(await original.push().shouldRetry)
            try await repo.deleteBookmark(local)
        } else {
            let repo = StoreMusicRepository(database: db)
            local = try await repo.createPlaylist(named: "Same", trackIDs: [])
            twin = await http.server.createPlaylist(name: "Same", trackIDs: [])
            #expect(await original.push().shouldRetry)
            try await repo.deletePlaylist(local)
        }
        let key = try #require(try db.outboxEntries().first?.id.uuidString.lowercased())
        try await db.writer.write { conn in
            let date = Date(timeIntervalSinceNow: -46 * 86400)
            try conn.execute(sql: "UPDATE outbox SET createdAt = ?", arguments: [date])
            try conn.execute(sql: "UPDATE creationRequest SET firstAttempt = ?", arguments: [date])
            // A changed catalog must not change the original bookmark body.
            try conn.execute(sql: "DELETE FROM book")
        }
        try db.writer.close()
        let reopened = try AppDatabase.openShared(directory: directory)
        let report = await engine(reopened, http).push()
        #expect(report.sent == 2, "\(report)")

        let path = bookmark ? "/v1/me/durable/bookmarks" : "/v1/me/durable/playlists"
        #expect(await http.paths == [path, path])
        #expect(await http.keys == [key, key])
        if bookmark {
            #expect(await http.server.bookmarkLabels() == [twin: "Same"])
        } else {
            #expect(await http.server.playlistIDs() == [twin])
        }
        #expect(try reopened.outboxEntries().isEmpty)
        #expect(try await reopened.writer.read { db in try CreationRequest.fetchCount(db) } == 0)
        try reopened.writer.close()
    }

    @Test(arguments: [404, 405, 410])
    func downgradeOrTombstoneDoesNotCreateAnotherPlaylist(status: Int) async throws {
        let db = try AppDatabase.inMemory()
        let http = LostReceiptServer()
        let me = try await AccountAPI(http: http).me()
        try db.setCodable(me.account, for: .account)
        let sync = engine(db, http)
        let repo = StoreMusicRepository(database: db)
        let local = try await repo.createPlaylist(named: "Offline", trackIDs: [])
        #expect(await sync.push().shouldRetry)
        let id = try #require(await http.server.playlistIDs().first)
        if status == 410 { await http.server.deletePlaylist(id) }
        try await repo.renamePlaylist(local, to: "Later edit")
        try db.setValue(nil, for: .account)
        await http.refuse(status)
        #expect(await sync.push().failed == 1)
        let issues = StoreSyncIssuesRepository(database: db)
        let failed = try #require(try await issues.issues().failedChanges.first)
        #expect(failed.canRetry == (status != 410))
        try await issues.retry(failed)
        await http.refuse(nil)
        if status == 410 {
            #expect(await sync.push().sent == 0)
            #expect(await http.server.playlistIDs().isEmpty)
            try await issues.discard(failed)
        } else {
            #expect(await sync.push().sent == 2)
            #expect(await http.server.playlistIDs() == [id])
            #expect(await http.server.playlist(id)?.name == "Later edit")
        }
        #expect(await http.paths.allSatisfy { $0 == "/v1/me/durable/playlists" })
        #expect(await Set(http.keys) == [failed.id.uuidString.lowercased()])
        #expect(try db.outboxEntries().isEmpty)
    }
}
