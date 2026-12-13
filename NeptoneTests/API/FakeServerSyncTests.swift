import Foundation
import GRDB
import Synchronization
import Testing
@testable import Neptone

final class SyncEventLog: Sendable {
    private let storage = Mutex<[String]>([])
    func add(_ items: [String]) { storage.withLock { $0.append(contentsOf: items) } }
    var entries: [String] { storage.withLock { $0 } }
}

/// The real sync engine, `LiveRemoteAPI` and generated client against the stateful fake.
struct FakeServerSyncTests {
    struct Rig {
        let server = FakeNeptoneServer()
        let database: AppDatabase
        let engine: SyncEngine
        let remote: LiveRemoteAPI
        let events = SyncEventLog()

        init() throws {
            database = try AppDatabase.inMemory()
            remote = LiveRemoteAPI(http: server, catalog: StoreCatalogLookup(database: database))
            let events = events
            engine = SyncEngine(
                database: database, remote: remote, pageSize: 2,
                onItemsDeleted: { refs in events.add(refs.map { "deleted \($0)" }) },
                onServerContact: { time in events.add(["contact \(Int(time.timeIntervalSince1970))"]) },
                onRevoked: { events.add(["revoked"]) },
                onAccountProblem: { error in events.add(["problem \(error)"]) }
            )
        }

        func read<T: Sendable>(_ body: @Sendable (Database) throws -> T) async throws -> T {
            try await database.writer.read(body)
        }

        func enqueue(_ mutation: OutboxMutation) async throws {
            try await database.writer.write { db in _ = try OutboxEntry.enqueue(mutation, in: db) }
        }

        var log: [String] { events.entries }
    }

    @Test func firstSyncFillsEveryKindFromFeedAndLists() async throws {
        let rig = try Rig()
        let report = try await rig.engine.pull()

        #expect(report.pages >= 4, "the snapshot pages at the engine's page size")
        let counts = try await rig.read { db in
            (try Track.fetchCount(db), try Album.fetchCount(db), try Artist.fetchCount(db), try Book.fetchCount(db), try Show.fetchCount(db), try Episode.fetchCount(db))
        }
        #expect(counts.0 == 3 && counts.1 == 1 && counts.2 == 1)
        #expect(counts.3 == 2 && counts.4 == 1 && counts.5 == 2)
        let book = try #require(try await rig.read { db in try Book.fetchOne(db, key: FakeNeptoneServer.bookID) })
        #expect(book.chapters.map(\.title) == ["Chapter One", "Chapter Two"])
        #expect(book.tracks.map(\.id) == [FakeNeptoneServer.bookTrackID])
        let episode = try #require(try await rig.read { db in try Episode.fetchOne(db, key: FakeNeptoneServer.episodeIDs[1]) })
        #expect(episode.showTitle == "Fake Show")
        #expect(episode.editionID != nil)
        let now = await rig.server.now
        #expect(rig.log.contains("contact \(Int(now.timeIntervalSince1970))"), "the server's Date counts as contact")
    }

    @Test func incrementalChangesUseTheCursor() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        await rig.server.clearRequests()
        await rig.server.renameTrack(FakeNeptoneServer.trackIDs[0], to: "Renamed Tone")

        let report = try await rig.engine.pull()

        #expect(!report.didFullResync)
        let title = try await rig.read { db in try Track.fetchOne(db, key: FakeNeptoneServer.trackIDs[0])?.title }
        #expect(title == "Renamed Tone")
        #expect(await rig.server.requests.contains { $0.hasPrefix("GET /v1/sync?cursor=c") })
    }

    @Test func expiredCursorFallsBackToAFullResyncWithoutLosingListKinds() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        await rig.server.expireCursors()
        await rig.server.renameTrack(FakeNeptoneServer.trackIDs[1], to: "After Expiry")
        await rig.server.expireCursors()

        let report = try await rig.engine.pull()

        #expect(report.didFullResync)
        #expect(report.deletedItems.isEmpty, "books and episodes come back from their lists, so nothing was lost")
        #expect(!rig.log.contains { $0.hasPrefix("deleted") })
        let (title, books) = try await rig.read { db in (try Track.fetchOne(db, key: FakeNeptoneServer.trackIDs[1])?.title, try Book.fetchCount(db)) }
        #expect(title == "After Expiry")
        #expect(books == 2)
    }

    @Test func revokedGrantsRemoveItemsAndReportThem() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        await rig.server.revokeLibrary("music-main")
        await rig.server.revokeLibrary("books-main")

        let report = try await rig.engine.pull()

        let (tracks, books, episodes) = try await rig.read { db in (try Track.fetchCount(db), try Book.fetchCount(db), try Episode.fetchCount(db)) }
        #expect(tracks == 0)
        #expect(books == 0)
        #expect(episodes == 2, "podcasts were not revoked")
        let deleted = Set(report.deletedItems)
        #expect(deleted.isSuperset(of: FakeNeptoneServer.trackIDs.map { MediaRef(.music, $0) }))
        #expect(deleted.contains(MediaRef(.audiobooks, FakeNeptoneServer.bookID)))
    }

    @Test func favouritesFollowsAndPlaylistsArePushedAndAcknowledged() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        let track = FakeNeptoneServer.trackIDs[0]
        try await StoreListeningStateRepository(database: rig.database).setFavorite(MediaRef(.music, track), true)
        try await rig.database.writer.write { db in
            try Playlist(id: "local-1", title: "Road Trip", trackIDs: [track]).insert(db)
            _ = try OutboxEntry.enqueue(.createPlaylist(localID: "local-1", name: "Road Trip", trackIDs: [track]), in: db)
            _ = try OutboxEntry.enqueue(.setFollowing(showID: FakeNeptoneServer.showID, isFollowing: true), in: db)
        }

        let push = await rig.engine.push()

        #expect(push.sent == 3)
        #expect(push.failed == 0)
        #expect(await rig.server.favouriteRefs() == ["music_track:\(track)"])
        #expect(await rig.server.isFollowing(FakeNeptoneServer.showID))
        let serverIDs = await rig.server.playlistIDs()
        #expect(serverIDs.count == 1)
        let local = try await rig.read { db in try Playlist.fetchAll(db) }
        #expect(local.map(\.id) == serverIDs, "the local id is replaced by the server's")
        #expect(local.first?.revision?.count == 32)
        #expect(local.first?.entryIDs.count == 1)

        // A later pull keeps both.
        _ = try await rig.engine.pull()
        let favourites = try await StoreListeningStateRepository(database: rig.database).favorites()
        #expect(favourites == [MediaRef(.music, track)])
        #expect(try await rig.read { db in try Playlist.fetchCount(db) } == 1)
    }

    @Test func playlistEditAgainstAStaleRevisionIsAConflict() async throws {
        let rig = try Rig()
        let id = await rig.server.createPlaylist(name: "Shared", trackIDs: [FakeNeptoneServer.trackIDs[0]])
        _ = try await rig.engine.pull()
        await rig.server.renamePlaylist(id, to: "Renamed Elsewhere")
        try await rig.enqueue(.renamePlaylist(playlistID: id, name: "Renamed Here"))

        let push = await rig.engine.push()

        #expect(push.conflicts == 1)
        #expect(await rig.server.playlist(id)?.name == "Renamed Elsewhere", "nothing was overwritten")
        let entry = try #require(try await rig.read { db in try OutboxEntry.fetchOne(db) })
        #expect(entry.state == .conflicted)
    }

    @Test func progressConflictShowsBothPositions() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        let book = MediaRef(.audiobooks, FakeNeptoneServer.bookID)
        let listening = StoreListeningStateRepository(database: rig.database)
        await rig.server.setBookProgress(book.id, trackID: FakeNeptoneServer.bookTrackID, positionMs: 30_000)
        try await listening.saveProgress(book, position: 90, isFinished: false, sync: true)

        let push = await rig.engine.push()

        #expect(push.conflicts == 1)
        let conflict = try #require(try await listening.progressConflicts().first)
        #expect(conflict.localPosition == 90)
        #expect(conflict.serverPosition == 30)
        #expect(conflict.serverRevision.count == 32)
        #expect(await rig.server.savedBookProgress(book.id)?.positionMs == 30_000)
    }

    @Test func progressIsSavedPerTrackAndRoundTrips() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        let book = MediaRef(.audiobooks, FakeNeptoneServer.bookID)
        let episode = MediaRef(.podcasts, FakeNeptoneServer.episodeIDs[0])
        let listening = StoreListeningStateRepository(database: rig.database)
        try await listening.saveProgress(book, position: 75, isFinished: false, sync: true)
        try await listening.saveProgress(episode, position: 12, isFinished: false, sync: true)

        let push = await rig.engine.push()

        #expect(push.sent == 2)
        let saved = try #require(await rig.server.savedBookProgress(book.id))
        #expect(saved.trackID == FakeNeptoneServer.bookTrackID)
        #expect(saved.positionMs == 75_000)
        #expect(await rig.server.savedEpisodeProgress(episode.id)?.positionMs == 12_000)

        // A second save uses If-Match with the stored revision.
        try await listening.saveProgress(book, position: 80, isFinished: false, sync: true)
        #expect(await rig.engine.push().sent == 1)
        #expect(await rig.server.savedBookProgress(book.id)?.positionMs == 80_000)
        let all = try await listening.allProgress()
        #expect(all[book]?.serverRevision == (await rig.server.savedBookProgress(book.id)?.revision))
    }

    @Test func idempotencyKeysReplayAndRejectReuse() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        let key = UUID()
        let create = OutboxMutation.createPlaylist(localID: "l", name: "Once", trackIDs: [])
        let first = try await rig.remote.send(create, idempotencyKey: key)
        let again = try await rig.remote.send(create, idempotencyKey: key)

        #expect(first.createdID == again.createdID)
        #expect(await rig.server.playlistIDs().count == 1, "the retry was a replay")
        await #expect(throws: RemoteAPIError.rejected(status: 422, code: "idempotency_key_reused")) {
            _ = try await rig.remote.send(.createPlaylist(localID: "l", name: "Different", trackIDs: []), idempotencyKey: key)
        }
    }

    @Test func revokedDeviceStopsSyncAndSignsOut() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        await rig.server.set(deviceDenied: true)

        await #expect(throws: RemoteAPIError.deviceRevoked) { _ = try await rig.engine.pull() }
        #expect(rig.log.contains("revoked"))
    }

    @Test func disabledAccountAndExpiredCertificateAreAccountProblems() async throws {
        let rig = try Rig()
        await rig.server.set(accountDisabled: true)
        await #expect(throws: RemoteAPIError.accountDisabled) { _ = try await rig.engine.pull() }
        await rig.server.set(accountDisabled: false, certificateExpired: true)
        await #expect(throws: RemoteAPIError.reenrollRequired) { _ = try await rig.engine.pull() }
        #expect(rig.log.contains("problem accountDisabled"))
        #expect(rig.log.contains("problem reenrollRequired"))
        #expect(!rig.log.contains("revoked"))
    }

    @Test func unreachableServerLeavesTheOutboxQueued() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        try await StoreListeningStateRepository(database: rig.database).setFavorite(MediaRef(.music, FakeNeptoneServer.trackIDs[2]), true)
        await rig.server.set(unreachable: true)

        let push = await rig.engine.push()

        #expect(push.sent == 0)
        #expect(push.stoppedOnTransientError != nil)
        #expect(try await rig.read { db in try OutboxEntry.fetchCount(db) } == 1)
        await rig.server.set(unreachable: false)
        #expect(await rig.engine.push().sent == 1)
    }
}
