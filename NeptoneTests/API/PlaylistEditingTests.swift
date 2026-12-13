import Foundation
import GRDB
import Testing
@testable import Neptone

/// Playlist editing end to end: the store's optimistic edits, the outbox, and the fake
/// NeptoneD that applies them.
@Suite("Playlist editing")
@MainActor
struct PlaylistEditingTests {
    let server = FakeNeptoneServer()
    let database = try! AppDatabase.inMemory()
    let tracks = FakeNeptoneServer.trackIDs

    private func connect() async throws -> AppDependencies {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), database: database))
        #expect(await dependencies.server?.refresh() == true)
        return dependencies
    }

    private func outbox() async throws -> [OutboxEntry] {
        try await database.writer.read { db in try OutboxEntry.fetchAll(db) }
    }

    @Test func aNewPlaylistFoldsEditsIntoItsCreateUntilSent() async throws {
        let dependencies = try await connect()
        let music = dependencies.music
        let id = try await music.createPlaylist(named: "Draft", trackIDs: [tracks[0], tracks[1]])
        try await music.addTracks([tracks[2]], toPlaylist: id)
        try await music.renamePlaylist(id, to: "Road Mix")
        try await music.moveEntry(at: 2, to: 0, inPlaylist: id)
        try await music.removeEntries(at: [1], fromPlaylist: id)

        let local = try #require(try await music.playlists().first { $0.id == id })
        #expect(local.title == "Road Mix" && local.trackIDs == [tracks[2], tracks[1]], "applied locally at once")
        let queued = try await outbox()
        #expect(queued.count == 1, "one create carries every edit made before it was sent")

        await server.clearRequests()
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.requests.filter { $0.hasPrefix("POST /v1/me/playlists") } == ["POST /v1/me/playlists"])
        let serverID = try #require(await server.playlistIDs().last)
        #expect(await server.playlist(serverID)?.name == "Road Mix")
        #expect(await server.playlist(serverID)?.trackIDs == [tracks[2], tracks[1]])
        let after = try await music.playlists()
        #expect(after.map(\.id) == [serverID], "the local id gives way to the server's")
        #expect(try await outbox().isEmpty)
    }

    @Test func editsToAServerPlaylistAreSentInOrder() async throws {
        let id = await server.createPlaylist(name: "Mix", trackIDs: [tracks[0], tracks[1], tracks[2]])
        let dependencies = try await connect()
        let music = dependencies.music

        try await music.moveEntry(at: 2, to: 0, inPlaylist: id)       // c a b
        try await music.removeEntries(at: [1], fromPlaylist: id)       // c b
        try await music.renamePlaylist(id, to: "Evening")
        #expect(try await music.playlists().first { $0.id == id }?.trackIDs == [tracks[2], tracks[1]])

        await server.clearRequests()
        #expect(await dependencies.server?.refresh() == true)
        let writes = await server.requests.filter { !$0.hasPrefix("GET") }
        #expect(writes == [
            "POST /v1/me/playlists/\(id)/items/move",
            "POST /v1/me/playlists/\(id)/items/remove",
            "PUT /v1/me/playlists/\(id)",
        ])
        #expect(await server.playlist(id)?.trackIDs == [tracks[2], tracks[1]])
        #expect(await server.playlist(id)?.name == "Evening")
        #expect(try await outbox().isEmpty)
    }

    @Test func anAddedSongCanBeRemovedOnceTheServerHasIt() async throws {
        let id = await server.createPlaylist(name: "Mix", trackIDs: [tracks[0]])
        let dependencies = try await connect()
        let music = dependencies.music

        try await music.addTracks([tracks[1], tracks[1], tracks[0]], toPlaylist: id)
        var local = try #require(try await music.playlists().first { $0.id == id })
        #expect(local.trackIDs == [tracks[0], tracks[1]], "duplicates and songs already there are skipped")
        #expect(local.unsyncedPositions == [1])
        await #expect(throws: PlaylistEditError.notYetSynced) {
            try await music.removeEntries(at: [1], fromPlaylist: id)
        }

        #expect(await dependencies.server?.refresh() == true)
        local = try #require(try await music.playlists().first { $0.id == id })
        #expect(local.unsyncedPositions.isEmpty, "the add's receipt brought the server's entry ids")
        try await music.removeEntries(at: [0], fromPlaylist: id)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.playlist(id)?.trackIDs == [tracks[1]])
    }

    @Test func deletingAPlaylistRemovesItEverywhere() async throws {
        let id = await server.createPlaylist(name: "Old", trackIDs: [tracks[0]])
        let dependencies = try await connect()
        try await dependencies.music.deletePlaylist(id)
        #expect(try await dependencies.music.playlists().isEmpty)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.playlist(id) == nil)
        #expect(try await dependencies.music.playlists().isEmpty, "the feed's delete doesn't bring it back")
    }

    @Test func deletingAnUnsentPlaylistNeverReachesTheServer() async throws {
        let dependencies = try await connect()
        let id = try await dependencies.music.createPlaylist(named: "Oops", trackIDs: [])
        try await dependencies.music.addTracks([tracks[0]], toPlaylist: id)
        try await dependencies.music.deletePlaylist(id)
        #expect(try await outbox().isEmpty)
        await server.clearRequests()
        #expect(await dependencies.server?.refresh() == true)
        #expect(!(await server.requests.contains { $0.hasPrefix("POST /v1/me/playlists") }))
    }

    @Test func anEditOnAPlaylistChangedElsewhereWaitsForTheListener() async throws {
        let id = await server.createPlaylist(name: "Shared", trackIDs: [tracks[0], tracks[1]])
        let dependencies = try await connect()
        await server.renamePlaylist(id, to: "Renamed Elsewhere")
        try await dependencies.music.removeEntries(at: [0], fromPlaylist: id)

        #expect(await dependencies.server?.refresh() == true)
        let issues = try await StoreSyncIssuesRepository(database: database).issues()
        #expect(issues.playlistConflicts.map(\.playlistID) == [id])
        let local = try await dependencies.music.playlists().first { $0.id == id }
        #expect(local?.trackIDs == [tracks[1]], "the feed's newer version doesn't overwrite the unsent edit")
    }

    @Test func theModelMapsRowsToEntriesWhenSongsAreMissing() async throws {
        let id = await server.createPlaylist(name: "Mix", trackIDs: [tracks[0], tracks[1], tracks[2]])
        let dependencies = try await connect()
        let model = LibraryModel(dependencies: dependencies)
        await model.start()
        let playlist = try #require(model.playlists.first { $0.id == id })
        #expect(playlist.positions == [0, 1, 2])

        model.movePlaylistRow(id, from: 0, to: 3)
        #expect(model.playlists.first { $0.id == id }?.items.map(\.id) == [tracks[1], tracks[2], tracks[0]], "optimistic")
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await dependencies.music.playlists().first { $0.id == id }?.trackIDs == [tracks[1], tracks[2], tracks[0]])
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.playlist(id)?.trackIDs == [tracks[1], tracks[2], tracks[0]])
    }
}
