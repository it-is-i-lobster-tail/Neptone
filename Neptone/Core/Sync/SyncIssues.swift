import Foundation
import GRDB

/// When `ServerSession` last tried and last managed to reach the server (key `.serverReachability`).
struct ServerReachability: Codable, Hashable, Sendable {
    var lastAttempt: Date
    var lastSuccess: Date?
    /// Why the last attempt failed (connection problems only); nil after a success.
    var failure: String?

    var isUnreachable: Bool { failure != nil }
}

/// A playlist edited here and elsewhere: this device's queued edits were refused because the
/// server's copy moved on. The listener chooses; nothing is merged automatically.
struct PlaylistConflict: Hashable, Sendable, Identifiable {
    enum Choice: Sendable {
        /// Replay this device's edits on top of the server's version.
        case keepMine
        /// Drop this device's edits and take the server's version.
        case takeServers
        /// Save this device's version as a new playlist and take the server's for this one.
        case duplicate
    }

    var playlistID: Playlist.ID
    var title: String
    /// This device's version.
    var localTrackCount: Int
    /// The server's revision when the edit was refused.
    var serverRevision: Revision?
    var editCount: Int
    var since: Date

    var id: Playlist.ID { playlistID }
}

/// A change the server refused for good (a removed item, an invalid edit). Kept so the
/// listener can see it, and try again or let it go.
struct FailedChange: Hashable, Sendable, Identifiable {
    var id: UUID
    var summary: String
    var reason: String
    var createdAt: Date
    var canRetry = true
}

struct SyncIssues: Hashable, Sendable {
    var playlistConflicts: [PlaylistConflict] = []
    var failedChanges: [FailedChange] = []
    var pendingCount = 0
    var reachability: ServerReachability?
}

/// Sync problems the listener resolves: playlist conflicts and refused changes (progress
/// conflicts go through `ListeningStateRepository`).
protocol SyncIssuesRepository: Sendable {
    func issues() async throws -> SyncIssues
    func resolve(_ conflict: PlaylistConflict, choosing choice: PlaylistConflict.Choice) async throws
    func retry(_ change: FailedChange) async throws
    func discard(_ change: FailedChange) async throws
    func changes() -> AsyncStream<Void>
}

struct StoreSyncIssuesRepository: SyncIssuesRepository {
    let database: AppDatabase
    var now: @Sendable () -> Date = Date.init

    func issues() async throws -> SyncIssues {
        try await database.writer.read { db in
            let entries = try OutboxEntry.order(Column("sequence")).fetchAll(db)
            var issues = SyncIssues()
            issues.pendingCount = entries.count { $0.state == .pending }
            issues.reachability = try AppDatabase.codable(ServerReachability.self, for: .serverReachability, in: db)
            let conflicted = entries.filter { $0.state == .conflicted && $0.mutation.playlistID != nil }
            let byPlaylist = Dictionary(grouping: conflicted) { $0.mutation.playlistID! }
            for (id, edits) in byPlaylist {
                let playlist = try Playlist.fetchOne(db, key: id)
                issues.playlistConflicts.append(PlaylistConflict(
                    playlistID: id,
                    title: playlist?.title ?? edits.compactMap(\.mutation.playlistName).last ?? "Playlist",
                    localTrackCount: playlist?.trackIDs.count ?? 0,
                    serverRevision: edits.compactMap(\.conflictRevision).last,
                    editCount: edits.count,
                    since: edits.map(\.createdAt).min() ?? Date()
                ))
            }
            issues.playlistConflicts.sort { $0.since < $1.since }
            issues.failedChanges = try entries.filter { $0.state == .failed }.map { entry in
                FailedChange(id: entry.id, summary: try Self.describe(entry.mutation, in: db), reason: Self.reason(entry.lastError),
                             createdAt: entry.createdAt, canRetry: Self.canRetry(entry.lastError))
            }
            return issues
        }
    }

    func resolve(_ conflict: PlaylistConflict, choosing choice: PlaylistConflict.Choice) async throws {
        let now = now()
        try await database.writer.write { db in
            let edits = try OutboxEntry.filter(Column("state") != OutboxState.failed.rawValue)
                .order(Column("sequence"))
                .fetchAll(db)
                .filter { $0.mutation.playlistID == conflict.playlistID }
            switch choice {
            case .keepMine:
                // Rebase: the next push sends these edits with the server's current revision.
                if let revision = conflict.serverRevision {
                    try db.execute(sql: "UPDATE playlist SET revision = ? WHERE id = ?", arguments: [revision, conflict.playlistID])
                }
                for var edit in edits where edit.state == .conflicted {
                    edit.state = .pending
                    edit.lastError = nil
                    edit.conflictRevision = nil
                    try edit.update(db)
                }
            case .takeServers, .duplicate:
                if choice == .duplicate, let mine = try Playlist.fetchOne(db, key: conflict.playlistID) {
                    let copy = Playlist(id: "local-\(UUID().uuidString)", title: "\(mine.title) (Copy)", trackIDs: mine.trackIDs)
                    try copy.insert(db)
                    try OutboxEntry.enqueue(.createPlaylist(localID: copy.id, name: copy.title, trackIDs: copy.trackIDs), in: db, now: now)
                }
                for edit in edits { try edit.delete(db) }
                // Nothing protects the local copy now; forget its revision so the next sync
                // replaces it with the server's version.
                try db.execute(sql: "UPDATE playlist SET revision = NULL WHERE id = ?", arguments: [conflict.playlistID])
            }
        }
    }

    func retry(_ change: FailedChange) async throws {
        try await database.writer.write { db in
            guard var entry = try OutboxEntry.fetchOne(db, key: change.id), entry.state == .failed,
                  Self.canRetry(entry.lastError) else { return }
            // A new create key could duplicate an item after a lost response.
            // Keep its route, payload and original replay deadline as well.
            if entry.mutation.isCreation {
                entry.state = .pending
                entry.lastError = nil
                try entry.update(db)
                return
            }
            try entry.delete(db)
            entry.id = UUID()
            entry.state = .pending
            entry.attempts = 0
            entry.lastError = nil
            try entry.insert(db)
        }
    }

    func discard(_ change: FailedChange) async throws {
        try await database.writer.write { db in
            guard let entry = try OutboxEntry.fetchOne(db, key: change.id), entry.state == .failed else { return }
            if entry.mutation.isCreation, let key = entry.mutation.serialKey {
                // Local IDs have no meaning on the server if the create is discarded.
                for edit in try OutboxEntry.filter(Column("sequence") > entry.sequence).fetchAll(db)
                where edit.mutation.serialKey == key {
                    try edit.delete(db)
                }
                switch entry.mutation {
                case .createBookmark(_, _, _, let id?): _ = try BookmarkRecord.deleteOne(db, key: id)
                case .createPlaylist(let id, _, _): _ = try Playlist.deleteOne(db, key: id)
                default: break
                }
            }
            try entry.delete(db)
        }
    }

    func changes() -> AsyncStream<Void> {
        database.changes(tracking: ["outbox", "keyValue", "playlist"])
    }

    private static func canRetry(_ error: String?) -> Bool {
        guard let error else { return true }
        return !error.contains("ambiguous_offline_create") && !error.contains("creation_deleted")
    }

    private static func reason(_ error: String?) -> String {
        guard let error else { return "The server refused this change." }
        if error.contains("ambiguous_offline_create") {
            return "The server can no longer confirm this change. Check your library before discarding the local copy and its pending edits."
        }
        if error.contains("creation_deleted") {
            return "This item was deleted on the server. Discard the local copy and its pending edits."
        }
        if error.hasPrefix("notFound") { return "It’s no longer on the server." }
        if error.hasPrefix("rejected") { return "The server refused this change." }
        if error.hasPrefix("cursorExpired") { return "The server asked for a full resync." }
        return "The server refused this change."
    }

    /// One line naming the change, with the item's title when it's in the library.
    static func describe(_ mutation: OutboxMutation, in db: Database) throws -> String {
        func title(_ ref: MediaRef) throws -> String {
            let found: String? = switch ref.kind {
            case .music: try Track.fetchOne(db, key: ref.id)?.title
            case .podcasts: try Episode.fetchOne(db, key: ref.id)?.title
            case .audiobooks: try Book.fetchOne(db, key: ref.id)?.title
            }
            return found.map { "\u{201C}\($0)\u{201D}" } ?? "an item"
        }
        func playlist(_ id: Playlist.ID) throws -> String {
            (try Playlist.fetchOne(db, key: id)?.title).map { "\u{201C}\($0)\u{201D}" } ?? "a playlist"
        }
        return switch mutation {
        case .setProgress(let ref, _, _, _): "Position in \(try title(ref))"
        case .addToPlaylist(let id, let track): "Add \(try title(MediaRef(.music, track))) to \(try playlist(id))"
        case .setFavorite(let ref, let on): "\(on ? "Favourite" : "Unfavourite") \(try title(ref))"
        case .setCollectionFavorite(let collection, _, let on): "\(on ? "Favourite" : "Unfavourite") \(collection == .album ? "an album" : "an artist")"
        case .setRating: "Rating"
        case .createPlaylist(_, let name, _): "Create playlist \u{201C}\(name)\u{201D}"
        case .renamePlaylist(let id, let name): "Rename \(try playlist(id)) to \u{201C}\(name)\u{201D}"
        case .deletePlaylist(let id): "Delete \(try playlist(id))"
        case .removeFromPlaylist(let id, _): "Remove songs from \(try playlist(id))"
        case .reorderPlaylist(let id, _), .movePlaylistEntry(let id, _, _, _): "Reorder \(try playlist(id))"
        case .setEpisodeState(let id, _, _, _): "Episode state for \(try title(MediaRef(.podcasts, id)))"
        case .setFollowing(_, let on): on ? "Follow a show" : "Unfollow a show"
        case .replaceEpisodeQueue: "Up Next order"
        case .replaceMusicQueue: "Music queue"
        case .createBookmark(let ref, _, _, _): "Bookmark in \(try title(ref))"
        case .deleteBookmark: "Delete a bookmark"
        case .reportPlay(_, let ref, _, _, _, _, _): "Play of \(try title(ref))"
        }
    }
}

extension OutboxMutation {
    var playlistName: String? {
        switch self {
        case .createPlaylist(_, let name, _), .renamePlaylist(_, let name): name
        default: nil
        }
    }
}
