import Foundation
import GRDB
import Testing
@testable import Neptone

/// Books, shows, episodes and positions from `/v1/sync` (NeptoneD 5da5016 and later), with
/// list reconciliation kept for servers whose feed carries music only.
@Suite("Spoken kinds in the change feed")
@MainActor
struct SpokenFeedTests {
    let database = try! AppDatabase.inMemory()

    private func connect(_ server: FakeNeptoneServer) async throws -> AppDependencies {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), database: database))
        let ok = await dependencies.server?.refresh()
        let failure = await dependencies.server?.lastError
        #expect(ok == true, "\(String(describing: failure))")
        return dependencies
    }

    private func listCalls(_ server: FakeNeptoneServer) async -> [String] {
        await server.requests.filter { $0.hasPrefix("GET /v1/books") || $0.hasPrefix("GET /v1/shows") || $0.hasPrefix("GET /v1/me/continue") }
    }

    @Test func aCurrentServerDeliversBooksShowsEpisodesAndPositionsInTheFeed() async throws {
        let server = FakeNeptoneServer()
        await server.setBookProgress(FakeNeptoneServer.threeFileBookID, trackID: FakeNeptoneServer.threeFileTrackIDs[1], positionMs: 4_000)
        await server.setBookProgress(FakeNeptoneServer.longBookID, trackID: FakeNeptoneServer.id(0xD4), positionMs: 1_000)
        let dependencies = try await connect(server)

        let books = try await dependencies.audiobooks.books()
        #expect(books.count == 3)
        let three = try #require(books.first { $0.id == FakeNeptoneServer.threeFileBookID })
        #expect(three.tracks.map(\.start) == [0, 10, 20], "tracks in play order from the feed, placed by start_ms")
        #expect(three.chapters.map(\.start) == [0, 6, 14], "chapter times made book-wide")
        #expect(three.artwork != nil, "books carry artwork hashes")
        #expect(try await dependencies.podcasts.shows().first?.artwork != nil)
        #expect(try await dependencies.podcasts.episodes().count == 2)

        let progress = try await dependencies.listening.allProgress()
        #expect(progress[MediaRef(.audiobooks, three.id)]?.position == 14, "book_progress maps track + offset to the book timeline")

        // The feed has been seen to carry them: the next round doesn't fetch the lists.
        let kinds = try #require(try database.codable(Set<String>.self, for: .feedKinds))
        #expect(kinds.isSuperset(of: ["book", "show", "episode", "book_progress"]))
        await server.clearRequests()
        #expect(await dependencies.server?.refresh() == true)
        let calls = await listCalls(server)
        #expect(!calls.contains { $0.hasPrefix("GET /v1/books?") || $0.hasPrefix("GET /v1/shows?") || $0 == "GET /v1/books" || $0 == "GET /v1/shows" }, "\(calls)")
    }

    @Test func positionsWrittenElsewhereArriveThroughTheFeed() async throws {
        let server = FakeNeptoneServer()
        let dependencies = try await connect(server)
        await server.setBookProgress(FakeNeptoneServer.bookID, trackID: FakeNeptoneServer.bookTrackID, positionMs: 42_000)
        #expect(await dependencies.server?.refresh() == true)
        let progress = try await dependencies.listening.allProgress()
        #expect(progress[MediaRef(.audiobooks, FakeNeptoneServer.bookID)]?.position == 42)
    }

    @Test func revokedSpokenLibrariesAreRemovedThroughTheFeed() async throws {
        let server = FakeNeptoneServer()
        let dependencies = try await connect(server)
        await server.revokeLibrary("books-main")
        #expect(await dependencies.server?.refresh() == true)
        #expect(try await dependencies.audiobooks.books().isEmpty)
    }

    @Test func anOlderServerStillFillsSpokenKindsFromTheLists() async throws {
        let server = FakeNeptoneServer(spokenInFeed: false)
        await server.setBookProgress(FakeNeptoneServer.bookID, trackID: FakeNeptoneServer.bookTrackID, positionMs: 30_000)
        let dependencies = try await connect(server)
        #expect(try await dependencies.audiobooks.books().count == 3)
        #expect(try await dependencies.podcasts.episodes().count == 2)
        #expect(try await dependencies.listening.allProgress()[MediaRef(.audiobooks, FakeNeptoneServer.bookID)]?.position == 30)
        let kinds = (try? database.codable(Set<String>.self, for: .feedKinds)) ?? nil
        #expect(kinds?.contains("book") != true)
        let calls = await listCalls(server)
        #expect(calls.contains { $0.hasPrefix("GET /v1/books") })
        #expect(calls.contains { $0.hasPrefix("GET /v1/me/continue") })

        // The snapshot's probe found books outside the feed: later rounds keep the lists even
        // though `/v1/me` features list the module.
        #expect(try database.codable(Set<String>.self, for: .listOnlyKinds)?.contains("book") == true)
        await server.clearRequests()
        await server.setBookProgress(FakeNeptoneServer.bookID, trackID: FakeNeptoneServer.bookTrackID, positionMs: 45_000)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await listCalls(server).contains { $0.hasPrefix("GET /v1/books") })
        #expect(try await dependencies.listening.allProgress()[MediaRef(.audiobooks, FakeNeptoneServer.bookID)]?.position == 45)
    }

    /// Kinds `/v1/me` features vouch for come from the feed from the first incremental round,
    /// even ones the feed hasn't delivered yet (no playlists, no favourites).
    @Test func featuresVouchForKindsTheFeedHasNotDeliveredYet() async throws {
        let server = FakeNeptoneServer()
        let dependencies = try await connect(server)
        let observed = (try? database.codable(Set<String>.self, for: .feedKinds)) ?? nil
        #expect(observed?.contains("playlist") != true, "the fake starts without playlists")
        #expect(((try? database.codable(Set<String>.self, for: .listOnlyKinds)) ?? nil)?.isEmpty ?? true)

        await server.clearRequests()
        #expect(await dependencies.server?.refresh() == true)
        let calls = await server.requests
        #expect(!calls.contains { $0.hasPrefix("GET /v1/me/playlists") || $0.hasPrefix("GET /v1/me/favourites") || $0.hasPrefix("GET /v1/books") || $0.hasPrefix("GET /v1/shows") }, "\(calls)")

        // A playlist made elsewhere then arrives through the feed.
        let id = await server.createPlaylist(name: "Elsewhere", trackIDs: [FakeNeptoneServer.trackIDs[0]])
        #expect(await dependencies.server?.refresh() == true)
        #expect(try await dependencies.music.playlists().contains { $0.id == id })
    }

    @Test func featureKindsNeedAKnownFeatureList() {
        #expect(LiveRemoteAPI.feedKinds(forFeatures: nil).isEmpty)
        #expect(LiveRemoteAPI.feedKinds(forFeatures: []).isEmpty)
        #expect(LiveRemoteAPI.feedKinds(forFeatures: ["music", "enrollment"]) == LiveRemoteAPI.listReconciledKinds)
    }
}

@Suite("Playlist drag reorder")
@MainActor
struct PlaylistMoveTests {
    @Test func aDragSendsOneMoveInsteadOfTheWholeOrder() async throws {
        let server = FakeNeptoneServer()
        let tracks = FakeNeptoneServer.trackIDs
        let id = await server.createPlaylist(name: "Mix", trackIDs: tracks)
        let database = try AppDatabase.inMemory()
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), database: database))
        #expect(await dependencies.server?.refresh() == true)
        let playlist = try #require(try await dependencies.music.playlists().first { $0.id == id })

        // Move the last entry before the first.
        _ = try await database.writer.write { db in
            try OutboxEntry.enqueue(.movePlaylistEntry(playlistID: id, entryID: playlist.entryIDs[2], before: playlist.entryIDs[0], after: nil), in: db)
        }
        await server.clearRequests()
        #expect(await dependencies.server?.refresh() == true)

        #expect(await server.requests.contains("POST /v1/me/playlists/\(id)/items/move"))
        #expect(await server.playlist(id)?.trackIDs == [tracks[2], tracks[0], tracks[1]])
        let local = try await dependencies.music.playlists().first { $0.id == id }
        #expect(local?.trackIDs == [tracks[2], tracks[0], tracks[1]], "the server's answer updates the local copy")
    }
}
