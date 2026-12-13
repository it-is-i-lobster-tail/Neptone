import Foundation
import GRDB
import Testing
@testable import Neptone

/// `/v1/sync` `playlist` (a summary: entries are fetched) and `favourite` changes from other
/// devices, against the fake NeptoneD.
struct PlaylistFavouriteFeedTests {
    typealias Rig = FakeServerSyncTests.Rig

    private func playlist(_ rig: Rig, _ id: String) async throws -> Playlist? {
        try await rig.read { db in try Playlist.fetchOne(db, key: id) }
    }

    @Test func playlistChangesFromAnotherDeviceRefreshItsEntries() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        let tracks = FakeNeptoneServer.trackIDs
        let id = await rig.server.createPlaylist(name: "Commute", trackIDs: [tracks[0]])
        _ = try await rig.engine.pull()
        #expect(try await playlist(rig, id)?.trackIDs == [tracks[0]], "created: entries fetched for the summary")

        await rig.server.renamePlaylist(id, to: "Morning")
        await rig.server.setPlaylistTracks(id, [tracks[2], tracks[1]])
        _ = try await rig.engine.pull()
        let changed = try #require(try await playlist(rig, id))
        #expect(changed.title == "Morning" && changed.trackIDs == [tracks[2], tracks[1]])
        #expect(changed.revision == (await rig.server.playlist(id))?.revision)

        // The same revision again (e.g. our own write echoed) needs no detail request.
        await rig.server.clearRequests()
        _ = try await rig.engine.pull()
        #expect(!(await rig.server.requests).contains("GET /v1/me/playlists/\(id)"))

        await rig.server.deletePlaylist(id)
        _ = try await rig.engine.pull()
        #expect(try await playlist(rig, id) == nil, "delete reason deleted removes it")
    }

    @Test func favouritesFromAnotherDeviceAreApplied() async throws {
        let rig = try Rig()
        _ = try await rig.engine.pull()
        let track = FakeNeptoneServer.trackIDs[1]
        await rig.server.addFavourite(kind: "music_track", id: track)
        await rig.server.addFavourite(kind: "album", id: FakeNeptoneServer.albumID)
        _ = try await rig.engine.pull()
        let favourites = try await StoreListeningStateRepository(database: rig.database).favorites()
        #expect(favourites.contains(MediaRef(.music, track)))
        #expect(try await StoreListeningStateRepository(database: rig.database).collectionFavorites()
            .contains(CollectionFavorite(collection: .album, id: FakeNeptoneServer.albumID)))

        await rig.server.removeFavourite(kind: "music_track", id: track)
        _ = try await rig.engine.pull()
        #expect(!(try await StoreListeningStateRepository(database: rig.database).favorites()).contains(MediaRef(.music, track)))
    }

    @Test func revokingALibraryRemovesItsFavourites() async throws {
        let rig = try Rig()
        let track = FakeNeptoneServer.trackIDs[0]
        await rig.server.addFavourite(kind: "music_track", id: track)
        _ = try await rig.engine.pull()
        #expect(try await StoreListeningStateRepository(database: rig.database).favorites().contains(MediaRef(.music, track)))

        await rig.server.revokeLibrary("music-main")
        _ = try await rig.engine.pull()
        #expect(!(try await StoreListeningStateRepository(database: rig.database).favorites()).contains(MediaRef(.music, track)), "access_revoked")
    }
}
