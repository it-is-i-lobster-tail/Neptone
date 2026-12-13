import Foundation
import GRDB

// Repositories over the on-device store. They never talk to the network: `SyncEngine` fills
// the catalog tables and drains the outbox these write into.

struct StoreMusicRepository: MusicRepository {
    let database: AppDatabase

    func artists() async throws -> [Artist] {
        try await database.writer.read { db in try Artist.order(Column("name")).fetchAll(db) }
    }

    func albums() async throws -> [Album] {
        try await database.writer.read { db in try Album.order(Column("releaseOrder")).fetchAll(db) }
    }

    func tracks() async throws -> [Track] {
        try await database.writer.read { db in try Track.order(Column("releaseOrder")).fetchAll(db) }
    }

    func playlists() async throws -> [Playlist] {
        try await database.writer.read { db in try Playlist.order(Column("title")).fetchAll(db) }
    }

    func addTrack(_ trackID: Track.ID, toPlaylist playlistID: Playlist.ID) async throws {
        try await addTracks([trackID], toPlaylist: playlistID)
    }

    func changes() -> AsyncStream<Void> {
        database.changes(tracking: ["artist", "album", "track", "playlist"])
    }
}

struct StorePodcastRepository: PodcastRepository {
    let database: AppDatabase

    func shows() async throws -> [Show] {
        try await database.writer.read { db in try Show.order(Column("title")).fetchAll(db) }
    }

    func episodes() async throws -> [Episode] {
        try await database.writer.read { db in try Episode.order(Column("publishedOrder").desc).fetchAll(db) }
    }

    func recentShowIDs() async throws -> [Show.ID] {
        try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT itemID FROM recent WHERE kind = ? ORDER BY listenedAt DESC", arguments: [MediaKind.podcasts.rawValue])
        }
    }

    func noteListened(toShow showID: Show.ID) async throws {
        try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO recent (kind, itemID, listenedAt) VALUES (?, ?, ?)
                ON CONFLICT(kind, itemID) DO UPDATE SET listenedAt = excluded.listenedAt
                """, arguments: [MediaKind.podcasts.rawValue, showID, Date()])
        }
    }

    func setPlayed(_ episodeID: Episode.ID, _ played: Bool) async throws {
        try await database.writer.write { db in
            guard var episode = try Episode.fetchOne(db, key: episodeID) else { return }
            episode.isNew = !played
            try episode.update(db)
            try OutboxEntry.enqueue(.setEpisodeState(episodeID: episodeID, read: played, pinned: nil, completed: played), in: db)
        }
    }

    func setFollowing(_ showID: Show.ID, _ following: Bool) async throws {
        try await database.writer.write { db in
            guard var show = try Show.fetchOne(db, key: showID), show.isFollowed != following else { return }
            show.isFollowed = following
            try show.update(db)
            try OutboxEntry.enqueue(.setFollowing(showID: showID, isFollowing: following), in: db)
        }
    }

    func changes() -> AsyncStream<Void> {
        database.changes(tracking: ["show", "episode", "recent"])
    }
}

struct StoreAudiobookRepository: AudiobookRepository {
    let database: AppDatabase

    func books() async throws -> [Book] {
        try await database.writer.read { db in try Book.order(Column("title")).fetchAll(db) }
    }

    func recentBookIDs() async throws -> [Book.ID] {
        try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT itemID FROM recent WHERE kind = ? ORDER BY listenedAt DESC", arguments: [MediaKind.audiobooks.rawValue])
        }
    }

    func noteListened(toBook bookID: Book.ID) async throws {
        try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO recent (kind, itemID, listenedAt) VALUES (?, ?, ?)
                ON CONFLICT(kind, itemID) DO UPDATE SET listenedAt = excluded.listenedAt
                """, arguments: [MediaKind.audiobooks.rawValue, bookID, Date()])
        }
    }

    func changes() -> AsyncStream<Void> {
        database.changes(tracking: ["book", "recent"])
    }
}

struct StoreListeningStateRepository: ListeningStateRepository {
    let database: AppDatabase
    var clock: any WallClock = SystemWallClock()

    func allProgress() async throws -> [MediaRef: PlaybackProgress] {
        try await database.writer.read { db in
            let records = try ProgressRecord.fetchAll(db)
            return Dictionary(records.map { ($0.progress.ref, $0.progress) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// Writes the position and, for synced kinds, queues it for the server in the same
    /// transaction, based on the last server revision this device saw.
    func saveProgress(_ ref: MediaRef, position: TimeInterval, isFinished: Bool, sync: Bool) async throws {
        let now = clock.now()
        try await database.writer.write { db in
            let existing = try ProgressRecord.fetchOne(db, key: ["kind": ref.kind.rawValue, "itemID": ref.id])
            let record = ProgressRecord(PlaybackProgress(
                ref: ref, position: position, isFinished: isFinished,
                updatedAt: now, serverRevision: existing?.serverRevision
            ))
            try record.save(db)
            if sync {
                try OutboxEntry.enqueue(
                    .setProgress(ref: ref, position: position, isFinished: isFinished, baseRevision: existing?.serverRevision),
                    in: db, now: now
                )
            }
        }
    }

    func queue() async throws -> [MediaRef] {
        try await database.writer.read { db in
            try QueueEntryRecord.order(Column("position")).fetchAll(db).map { MediaRef($0.kind, $0.itemID) }
        }
    }

    func saveQueue(_ refs: [MediaRef]) async throws {
        try await database.writer.write { db in
            try QueueEntryRecord.deleteAll(db)
            for (index, ref) in refs.enumerated() {
                try QueueEntryRecord(position: index, kind: ref.kind, itemID: ref.id).insert(db)
            }
        }
    }

    func upNext() async throws -> [Episode.ID] {
        try await database.writer.read { db in try AppDatabase.codable([Episode.ID].self, for: .episodeQueue, in: db) ?? [] }
    }

    func saveUpNext(_ episodeIDs: [Episode.ID]) async throws {
        let now = clock.now()
        try await database.writer.write { db in
            let current = try AppDatabase.codable([Episode.ID].self, for: .episodeQueue, in: db) ?? []
            guard current != episodeIDs else { return }
            try AppDatabase.setCodable(episodeIDs, for: .episodeQueue, in: db)
            let revision = try AppDatabase.value(for: .episodeQueueRevision, in: db)
            try OutboxEntry.enqueue(.replaceEpisodeQueue(episodeIDs: episodeIDs, baseRevision: revision), in: db, now: now)
        }
    }

    func saveMusicQueue(_ trackIDs: [Track.ID], currentIndex: Int, position: TimeInterval) async throws {
        let now = clock.now()
        try await database.writer.write { db in
            let current = try AppDatabase.codable([Track.ID].self, for: .musicQueue, in: db)
            guard current != trackIDs else { return }
            try AppDatabase.setCodable(trackIDs, for: .musicQueue, in: db)
            let revision = try AppDatabase.value(for: .musicQueueRevision, in: db)
            try OutboxEntry.enqueue(.replaceMusicQueue(
                trackIDs: trackIDs, currentIndex: currentIndex,
                positionMs: Int64(max(0, position) * 1000), baseRevision: revision
            ), in: db, now: now)
        }
    }

    func upNextChanges() -> AsyncStream<Void> {
        database.changes(tracking: ["keyValue"])
    }

    func favorites() async throws -> Set<MediaRef> {
        try await database.writer.read { db in
            Set(try FavoriteRecord.fetchAll(db).map { MediaRef($0.kind, $0.itemID) })
        }
    }

    func setFavorite(_ ref: MediaRef, _ isFavorite: Bool) async throws {
        let now = clock.now()
        try await database.writer.write { db in
            if isFavorite {
                try FavoriteRecord(kind: ref.kind, itemID: ref.id, createdAt: now).save(db)
            } else {
                _ = try FavoriteRecord.deleteOne(db, key: ["kind": ref.kind.rawValue, "itemID": ref.id])
            }
            try OutboxEntry.enqueue(.setFavorite(ref: ref, isFavorite: isFavorite), in: db, now: now)
        }
    }

    func collectionFavorites() async throws -> Set<CollectionFavorite> {
        try await database.writer.read { db in Set(try CollectionFavoriteRecord.fetchAll(db).map(\.favorite)) }
    }

    func setFavorite(_ favorite: CollectionFavorite, _ isFavorite: Bool) async throws {
        let now = clock.now()
        try await database.writer.write { db in
            if isFavorite {
                try CollectionFavoriteRecord(collection: favorite.collection, itemID: favorite.id, createdAt: now).save(db)
            } else {
                _ = try CollectionFavoriteRecord.deleteOne(db, key: ["collection": favorite.collection.rawValue, "itemID": favorite.id])
            }
            try OutboxEntry.enqueue(.setCollectionFavorite(collection: favorite.collection, id: favorite.id, isFavorite: isFavorite), in: db, now: now)
        }
    }

    func bookmarks() async throws -> [BookmarkRecord] {
        try await database.writer.read { db in try BookmarkRecord.order(Column("createdAt").desc).fetchAll(db) }
    }

    func addBookmark(_ ref: MediaRef, at position: TimeInterval, note: String) async throws {
        guard ref.kind.isSpokenAudio else { return }
        let now = clock.now()
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        try await database.writer.write { db in
            let id = "local-\(UUID().uuidString)"
            try BookmarkRecord(id: id, kind: ref.kind, itemID: ref.id, position: max(0, position), note: note, createdAt: now).insert(db)
            try OutboxEntry.enqueue(.createBookmark(ref: ref, position: max(0, position), note: note, localID: id), in: db, now: now)
        }
    }

    /// A bookmark whose create was never sent is forgotten; otherwise the delete follows the
    /// create (and is moved to the server's id when the create's receipt arrives).
    func deleteBookmark(_ id: BookmarkRecord.ID) async throws {
        let now = clock.now()
        try await database.writer.write { db in
            _ = try BookmarkRecord.deleteOne(db, key: id)
            if !id.hasPrefix("local-") {
                try OutboxEntry.enqueue(.deleteBookmark(id: id), in: db, now: now)
                return
            }
            let create = try OutboxEntry.fetchAll(db).first { entry in
                if case .createBookmark(_, _, _, let localID) = entry.mutation { localID == id } else { false }
            }
            if let create, create.attempts == 0 || create.state == .failed {
                try create.delete(db)
            } else if create != nil {
                try OutboxEntry.enqueue(.deleteBookmark(id: id), in: db, now: now)
            }
        }
    }

    func progressConflicts() async throws -> [ProgressConflict] {
        try await database.writer.read { db in
            try OutboxEntry.filter(Column("state") == OutboxState.conflicted.rawValue)
                .order(Column("sequence"))
                .fetchAll(db)
                .compactMap(ProgressConflict.init)
                .map { conflict in
                    var conflict = conflict
                    conflict.localUpdatedAt = try ProgressRecord.fetchOne(db, key: ["kind": conflict.ref.kind.rawValue, "itemID": conflict.ref.id])?.updatedAt
                    return conflict
                }
        }
    }

    /// Applies the listener's choice against the fresh server revision.
    ///
    /// * `.server`: adopt the server position and drop the local write.
    /// * `.local`: replace the conflicted write with a new one (new idempotency key) based on
    ///   the server revision we were shown, so it applies exactly once.
    func resolveConflict(_ conflict: ProgressConflict, keeping choice: ProgressConflict.Choice) async throws {
        let now = clock.now()
        try await database.writer.write { db in
            guard let entry = try OutboxEntry.fetchOne(db, key: conflict.outboxID), entry.state == .conflicted,
                  case .setProgress(let ref, let position, let isFinished, _) = entry.mutation,
                  let revision = entry.conflictRevision else { return }
            try entry.delete(db)
            switch choice {
            case .server:
                try ProgressRecord(PlaybackProgress(
                    ref: ref, position: entry.conflictPosition ?? 0, isFinished: entry.conflictIsFinished ?? false,
                    updatedAt: now, serverRevision: revision
                )).save(db)
            case .local:
                try ProgressRecord(PlaybackProgress(
                    ref: ref, position: position, isFinished: isFinished, updatedAt: now, serverRevision: revision
                )).save(db)
                try OutboxEntry.enqueue(
                    .setProgress(ref: ref, position: position, isFinished: isFinished, baseRevision: revision),
                    in: db, now: now
                )
            }
        }
    }

    func changes() -> AsyncStream<Void> {
        database.changes(tracking: ["progress", "favorite", "collectionFavorite", "bookmark", "outbox"])
    }
}

extension ProgressConflict {
    init?(_ entry: OutboxEntry) {
        guard entry.state == .conflicted,
              case .setProgress(let ref, let position, let isFinished, _) = entry.mutation,
              let serverRevision = entry.conflictRevision else { return nil }
        self.init(
            ref: ref, localPosition: position, localIsFinished: isFinished,
            serverPosition: entry.conflictPosition ?? 0, serverIsFinished: entry.conflictIsFinished ?? false,
            serverRevision: serverRevision, outboxID: entry.id
        )
    }
}
