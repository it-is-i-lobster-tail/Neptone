import Foundation
import GRDB

/// A playlist edit that can't be expressed yet: the rows involved (or the whole playlist)
/// aren't known to the server, so there is no entry id to address.
enum PlaylistEditError: Error, Equatable {
    case notYetSynced
}

// Playlist edits over the store: applied to the local copy at once (optimistic) and queued in
// the outbox in the same transaction. The sync engine sends them in order per playlist; a
// `stale_revision` answer holds the rest back for the listener (Settings › Sync).
//
// Entry ids: removing and moving address the server's entry ids. A track appended here gets a
// `pending-` placeholder until the add's receipt brings the server's playlist; until then that
// row can't be moved or removed. A playlist created here (`local-` id) has no entries at all:
// while its create hasn't been attempted, edits fold into the create itself.
extension StoreMusicRepository {
    static let pendingEntryPrefix = "pending-"

    func createPlaylist(named name: String, trackIDs: [Track.ID]) async throws -> Playlist.ID {
        let id = "local-\(UUID().uuidString)"
        let unique = trackIDs.reduce(into: [Track.ID]()) { if !$0.contains($1) { $0.append($1) } }
        try await database.writer.write { db in
            try Playlist(id: id, title: name, trackIDs: unique).insert(db)
            try OutboxEntry.enqueue(.createPlaylist(localID: id, name: name, trackIDs: unique), in: db)
        }
        return id
    }

    func renamePlaylist(_ id: Playlist.ID, to name: String) async throws {
        try await database.writer.write { db in
            guard var playlist = try Playlist.fetchOne(db, key: id), playlist.title != name else { return }
            playlist.title = name
            try playlist.update(db)
            if var create = try Self.unsentCreate(id, in: db), case .createPlaylist(let localID, _, let tracks) = create.mutation {
                create.mutation = .createPlaylist(localID: localID, name: name, trackIDs: tracks)
                try create.update(db)
            } else {
                try OutboxEntry.enqueue(.renamePlaylist(playlistID: id, name: name), in: db)
            }
        }
    }

    func setRating(_ trackID: Track.ID, stars: Int?) async throws {
        try await database.writer.write { db in
            guard var track = try Track.fetchOne(db, key: trackID), track.rating != stars else { return }
            track.rating = stars
            try track.update(db)
            try OutboxEntry.enqueue(.setRating(target: .track, id: trackID, stars: stars), in: db)
        }
    }

    func deletePlaylist(_ id: Playlist.ID) async throws {
        try await database.writer.write { db in
            guard let playlist = try Playlist.fetchOne(db, key: id) else { return }
            try playlist.delete(db)
            if try Self.unsentCreate(id, in: db) != nil {
                // Never reached the server: forget it and everything queued for it.
                for entry in try OutboxEntry.fetchAll(db) where entry.mutation.playlistID == id { try entry.delete(db) }
            } else {
                try OutboxEntry.enqueue(.deletePlaylist(playlistID: id), in: db)
            }
        }
    }

    func addTracks(_ trackIDs: [Track.ID], toPlaylist id: Playlist.ID) async throws {
        try await database.writer.write { db in
            guard var playlist = try Playlist.fetchOne(db, key: id) else { return }
            let added = trackIDs.reduce(into: [Track.ID]()) { result, track in
                if !playlist.trackIDs.contains(track), !result.contains(track) { result.append(track) }
            }
            guard !added.isEmpty else { return }
            let aligned = playlist.entryIDs.count == playlist.trackIDs.count
            playlist.trackIDs += added
            if var create = try Self.unsentCreate(id, in: db), case .createPlaylist(let localID, let name, _) = create.mutation {
                try playlist.update(db)
                create.mutation = .createPlaylist(localID: localID, name: name, trackIDs: playlist.trackIDs)
                try create.update(db)
                return
            }
            if aligned, !playlist.entryIDs.isEmpty || !id.hasPrefix("local-") {
                playlist.entryIDs += added.map { _ in Self.pendingEntryPrefix + UUID().uuidString }
            }
            try playlist.update(db)
            for track in added {
                try OutboxEntry.enqueue(.addToPlaylist(playlistID: id, trackID: track), in: db)
            }
        }
    }

    /// Removes rows by their index in `Playlist.trackIDs`.
    func removeEntries(at offsets: IndexSet, fromPlaylist id: Playlist.ID) async throws {
        try await database.writer.write { db in
            guard var playlist = try Playlist.fetchOne(db, key: id) else { return }
            let offsets = offsets.filter { playlist.trackIDs.indices.contains($0) }
            guard !offsets.isEmpty else { return }
            if var create = try Self.unsentCreate(id, in: db), case .createPlaylist(let localID, let name, _) = create.mutation {
                playlist.trackIDs.remove(atOffsets: IndexSet(offsets))
                try playlist.update(db)
                create.mutation = .createPlaylist(localID: localID, name: name, trackIDs: playlist.trackIDs)
                try create.update(db)
                return
            }
            let entries = try Self.confirmedEntries(at: offsets, of: playlist)
            playlist.trackIDs.remove(atOffsets: IndexSet(offsets))
            playlist.entryIDs.remove(atOffsets: IndexSet(offsets))
            try playlist.update(db)
            try OutboxEntry.enqueue(.removeFromPlaylist(playlistID: id, entryIDs: entries), in: db)
        }
    }

    /// Moves one row, with `List.onMove` semantics: `destination` is an index in the order
    /// before the move. Sent as one `items/move` next to the nearest row the server knows.
    func moveEntry(at source: Int, to destination: Int, inPlaylist id: Playlist.ID) async throws {
        try await database.writer.write { db in
            guard var playlist = try Playlist.fetchOne(db, key: id), playlist.trackIDs.indices.contains(source),
                  destination >= 0, destination <= playlist.trackIDs.count,
                  destination != source, destination != source + 1 else { return }
            if var create = try Self.unsentCreate(id, in: db), case .createPlaylist(let localID, let name, _) = create.mutation {
                playlist.trackIDs.move(fromOffsets: IndexSet(integer: source), toOffset: destination)
                try playlist.update(db)
                create.mutation = .createPlaylist(localID: localID, name: name, trackIDs: playlist.trackIDs)
                try create.update(db)
                return
            }
            let moving = try Self.confirmedEntries(at: [source], of: playlist)[0]
            playlist.trackIDs.move(fromOffsets: IndexSet(integer: source), toOffset: destination)
            playlist.entryIDs.move(fromOffsets: IndexSet(integer: source), toOffset: destination)
            try playlist.update(db)
            let index = playlist.entryIDs.firstIndex(of: moving)!
            let isConfirmed = { (entry: String) in !entry.hasPrefix(Self.pendingEntryPrefix) }
            if let after = playlist.entryIDs[..<index].last(where: isConfirmed) {
                try OutboxEntry.enqueue(.movePlaylistEntry(playlistID: id, entryID: moving, before: nil, after: after), in: db)
            } else if let before = playlist.entryIDs[(index + 1)...].first(where: isConfirmed) {
                try OutboxEntry.enqueue(.movePlaylistEntry(playlistID: id, entryID: moving, before: before, after: nil), in: db)
            }
        }
    }

    /// The pending create of a playlist made here, while it can still be rewritten.
    private static func unsentCreate(_ id: Playlist.ID, in db: Database) throws -> OutboxEntry? {
        guard id.hasPrefix("local-") else { return nil }
        return try OutboxEntry
            .filter(Column("state") == OutboxState.pending.rawValue && Column("attempts") == 0)
            .fetchAll(db)
            .first { entry in
                if case .createPlaylist(let localID, _, _) = entry.mutation { localID == id } else { false }
            }
    }

    private static func confirmedEntries(at offsets: some Collection<Int>, of playlist: Playlist) throws -> [String] {
        guard playlist.entryIDs.count == playlist.trackIDs.count else { throw PlaylistEditError.notYetSynced }
        let entries = offsets.map { playlist.entryIDs[$0] }
        guard entries.allSatisfy({ !$0.hasPrefix(pendingEntryPrefix) }) else { throw PlaylistEditError.notYetSynced }
        return entries
    }
}

extension Playlist {
    /// Rows whose entry the server doesn't know yet (can't be moved or removed).
    var unsyncedPositions: Set<Int> {
        if id.hasPrefix("local-"), entryIDs.isEmpty { return [] }
        var positions = Set<Int>()
        for index in trackIDs.indices where index >= entryIDs.count || entryIDs[index].hasPrefix(StoreMusicRepository.pendingEntryPrefix) {
            positions.insert(index)
        }
        return positions
    }
}
