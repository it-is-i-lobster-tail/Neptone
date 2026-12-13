#if DEBUG
import Foundation
import GRDB

/// Situations for `--fake-server -fakeScenario <name>` (UI tests and screenshots): each puts
/// the fake server and the store into a state the sync screens must explain.
enum FakeScenario: String, CaseIterable, Sendable {
    case revoked, disabled, reenroll, unreachable
    case offlineApproaching, offlineExpired
    case progressConflict, playlistConflict, failedChange
    /// Two songs and a book downloaded (Settings › Downloads › Storage).
    case downloaded

    /// Runs before the app's first refresh.
    func prepare(server: FakeNeptoneServer, database: AppDatabase, downloads: (any DownloadsRepository)? = nil) async throws {
        switch self {
        case .downloaded:
            let tracks = FakeNeptoneServer.trackIDs
            await downloads?.enqueue([
                DownloadRequest(ref: MediaRef(.music, tracks[0]), title: "Opening Tone", audioVersion: "", expectedDigest: nil),
                DownloadRequest(ref: MediaRef(.music, tracks[1]), title: "Second Tone", audioVersion: "", expectedDigest: nil),
                DownloadRequest(ref: MediaRef(.audiobooks, FakeNeptoneServer.bookID), title: "Fake Book", audioVersion: "", expectedDigest: nil),
            ])
        case .revoked: await server.set(deviceDenied: true)
        case .disabled: await server.set(accountDisabled: true)
        case .reenroll: await server.set(certificateExpired: true)
        case .unreachable: try await lastReached(daysAgo: 2, server: server, database: database)
        case .offlineApproaching: try await lastReached(daysAgo: 26, server: server, database: database)
        case .offlineExpired: try await lastReached(daysAgo: 31, server: server, database: database)
        case .progressConflict:
            let book = FakeNeptoneServer.bookID
            await server.setBookProgress(book, trackID: FakeNeptoneServer.bookTrackID, positionMs: 20_000)
            let revision = await server.savedBookProgress(book)?.revision ?? ""
            let ref = MediaRef(.audiobooks, book)
            try await database.writer.write { db in
                try ProgressRecord(PlaybackProgress(ref: ref, position: 8, isFinished: false, updatedAt: Date().addingTimeInterval(-600), serverRevision: nil)).save(db)
                var entry = try OutboxEntry.enqueue(.setProgress(ref: ref, position: 8, isFinished: false, baseRevision: nil), in: db)
                entry.state = .conflicted
                entry.attempts = 1
                entry.conflictPosition = 20
                entry.conflictIsFinished = false
                entry.conflictRevision = revision
                try entry.update(db)
            }
        case .playlistConflict:
            let tracks = FakeNeptoneServer.trackIDs
            let id = await server.createPlaylist(name: "Road Trip", trackIDs: [tracks[0]])
            await server.setPlaylistTracks(id, [tracks[0], tracks[1]]) // changed on another device
            let current = await server.playlist(id)?.revision
            try await database.writer.write { db in
                try Playlist(id: id, title: "Road Trip", trackIDs: [tracks[0], tracks[2]], revision: "stale").save(db)
                var entry = try OutboxEntry.enqueue(.addToPlaylist(playlistID: id, trackID: tracks[2]), in: db)
                entry.state = .conflicted
                entry.attempts = 1
                entry.lastError = "stale_revision"
                entry.conflictRevision = current
                try entry.update(db)
            }
        case .failedChange:
            try await database.writer.write { db in
                var entry = try OutboxEntry.enqueue(.setFavorite(ref: MediaRef(.music, FakeNeptoneServer.trackIDs[0]), isFavorite: true), in: db)
                entry.state = .failed
                entry.attempts = 1
                entry.lastError = "rejected(\"invalid_request\")"
                try entry.update(db)
            }
        }
    }

    /// The last successful contact was `daysAgo` days ago and the server can't be reached now.
    private func lastReached(daysAgo: Double, server: FakeNeptoneServer, database: AppDatabase) async throws {
        let then = Date().addingTimeInterval(-daysAgo * 86_400)
        try database.setCodable(OfflinePolicy.contact(serverTime: then, wallClock: then, monotonic: nil), for: .offlineClock)
        try database.setCodable(ServerReachability(lastAttempt: then, lastSuccess: then, failure: nil), for: .serverReachability)
        await server.set(unreachable: true)
    }
}
#endif
