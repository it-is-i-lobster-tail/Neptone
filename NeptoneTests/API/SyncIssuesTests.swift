import Foundation
import GRDB
import Testing
@testable import Neptone

/// Settings › Sync: playlist and progress conflicts, refused changes, and the status the
/// library and Settings show for each account and connection state.
@Suite("Sync issues")
@MainActor
struct SyncIssuesTests {
    let server = FakeNeptoneServer()

    private func start(_ scenario: FakeScenario?) async throws -> (AppDependencies, SyncModel) {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), scenario: scenario))
        await dependencies.prepare?()
        _ = await dependencies.server?.refresh()
        let model = SyncModel()
        await model.bind(dependencies)
        await model.reload()
        return (dependencies, model)
    }

    private func database(_ dependencies: AppDependencies) throws -> StoreSyncIssuesRepository {
        try #require(dependencies.syncIssues as? StoreSyncIssuesRepository)
    }

    @Test(arguments: [
        (FakeScenario.revoked, "revoked"), (.disabled, "disabled"), (.reenroll, "reenroll"),
        (.unreachable, "unreachable"), (.unreachableForAYear, "unreachable"),
        (.progressConflict, "conflicts"), (.playlistConflict, "conflicts"), (.failedChange, "failed"),
    ])
    func eachScenarioHasItsStatus(_ scenario: FakeScenario, _ name: String) async throws {
        let (_, model) = try await start(scenario)
        #expect(model.health.name == name, "\(model.health)")
        #expect(model.health.isAttention)
    }

    @Test func aHealthyConnectionIsUpToDate() async throws {
        let (_, model) = try await start(nil)
        #expect(model.health == .ok)
        #expect(model.issues.reachability?.lastSuccess != nil)
    }

    @Test func aYearWithoutTheServerIsOnlyUnreachable() async throws {
        let (_, model) = try await start(.unreachableForAYear)
        guard case .unreachable(let lastSuccess?) = model.health else {
            Issue.record("expected unreachable, got \(model.health)")
            return
        }
        #expect(lastSuccess < Date().addingTimeInterval(-365 * 86_400))
        #expect(model.health.message.contains("Downloads keep playing"))
    }

    @Test func keepMineReplaysTheEditOnTheServersVersion() async throws {
        let (dependencies, model) = try await start(.playlistConflict)
        let conflict = try #require(model.issues.playlistConflicts.first)
        #expect(conflict.title == "Road Trip" && conflict.editCount == 1)

        try await database(dependencies).resolve(conflict, choosing: .keepMine)
        #expect(await dependencies.server?.refresh() == true)

        let tracks = FakeNeptoneServer.trackIDs
        #expect(await server.playlist(conflict.playlistID)?.trackIDs == [tracks[0], tracks[1], tracks[2]])
        await model.reload()
        #expect(model.health == .ok)
    }

    @Test func takeServersDropsTheLocalEdits() async throws {
        let (dependencies, model) = try await start(.playlistConflict)
        let conflict = try #require(model.issues.playlistConflicts.first)

        try await database(dependencies).resolve(conflict, choosing: .takeServers)
        #expect(await dependencies.server?.refresh() == true)

        let tracks = FakeNeptoneServer.trackIDs
        let local = try await dependencies.music.playlists().first { $0.id == conflict.playlistID }
        #expect(local?.trackIDs == [tracks[0], tracks[1]])
        #expect(await server.playlist(conflict.playlistID)?.trackIDs == [tracks[0], tracks[1]])
        await model.reload()
        #expect(model.health == .ok)
    }

    @Test func duplicateSavesThisDevicesVersionAsANewPlaylist() async throws {
        let (dependencies, model) = try await start(.playlistConflict)
        let conflict = try #require(model.issues.playlistConflicts.first)

        try await database(dependencies).resolve(conflict, choosing: .duplicate)
        #expect(await dependencies.server?.refresh() == true)

        let tracks = FakeNeptoneServer.trackIDs
        var names: [String: [String]] = [:]
        for id in await server.playlistIDs() {
            if let playlist = await server.playlist(id) { names[playlist.name] = playlist.trackIDs }
        }
        #expect(names["Road Trip"] == [tracks[0], tracks[1]])
        #expect(names["Road Trip (Copy)"] == [tracks[0], tracks[2]])
        let local = try await dependencies.music.playlists().map(\.title).sorted()
        #expect(local == ["Road Trip", "Road Trip (Copy)"])
    }

    @Test func progressConflictShowsBothPositionsAndAppliesTheChoice() async throws {
        let (dependencies, model) = try await start(.progressConflict)
        let conflict = try #require(model.progressConflicts.first)
        #expect(conflict.localPosition == 8 && conflict.serverPosition == 20)
        #expect(conflict.localUpdatedAt != nil, "the time this iPhone saved it")

        try await dependencies.listening.resolveConflict(conflict, keeping: .local)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.savedBookProgress(FakeNeptoneServer.bookID)?.positionMs == 8_000)
        await model.reload()
        #expect(model.progressConflicts.isEmpty && model.health == .ok)
    }

    @Test func aRefusedPlaylistEditIsShownThenTheServersCopyIsAccepted() async throws {
        let playlistID = await server.createPlaylist(name: "Road", trackIDs: Array(FakeNeptoneServer.trackIDs.prefix(2)))
        let (dependencies, model) = try await start(nil)
        let store = try database(dependencies).database
        // This device renamed it; the server refused the edit for good.
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE playlist SET title = ? WHERE id = ?", arguments: ["Mine", playlistID])
            var entry = try OutboxEntry.enqueue(.renamePlaylist(playlistID: playlistID, name: "Mine"), in: db)
            entry.state = .failed
            entry.attempts = 1
            entry.lastError = "rejected(\"invalid_request\")"
            try entry.update(db)
        }
        await server.renamePlaylist(playlistID, to: "Theirs")
        #expect(await dependencies.server?.refresh() == true)

        let title = try await store.writer.read { db in try Playlist.fetchOne(db, key: playlistID)?.title }
        #expect(title == "Theirs", "the server's copy is accepted")
        await model.reload()
        #expect(model.health.name == "failed", "\(model.health)")
        let change = try #require(model.issues.failedChanges.first)
        #expect(change.summary == "Rename \u{201C}Theirs\u{201D} to \u{201C}Mine\u{201D}", "the refused edit stays listed: \(change.summary)")
    }

    @Test func refusedChangesCanBeRetriedOrDiscarded() async throws {
        let (dependencies, model) = try await start(.failedChange)
        let change = try #require(model.issues.failedChanges.first)
        #expect(change.summary == "Favourite \u{201C}Opening Tone\u{201D}")

        // Discarding leaves the server as it is.
        try await database(dependencies).discard(change)
        await model.reload()
        #expect(model.issues.failedChanges.isEmpty)
        #expect(await server.favouriteRefs().isEmpty)

        // Retrying sends it again under a new idempotency key.
        let (again, retryModel) = try await start(.failedChange)
        let retried = try #require(retryModel.issues.failedChanges.first)
        try await database(again).retry(retried)
        #expect(await again.server?.refresh() == true)
        #expect(await server.favouriteRefs() == ["music_track:\(FakeNeptoneServer.trackIDs[0])"])
        await retryModel.reload()
        #expect(retryModel.health == .ok)
    }
}
