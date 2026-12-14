import Foundation
import GRDB

/// Moves state between the on-device store and NeptoneD through `RemoteAPI`.
///
/// * **Pull** applies the paged change feed (upserts, deletions) since the stored cursor. Each
///   page and its cursor commit in one transaction. If the server says the cursor is too old,
///   it fetches the whole catalog and replaces the cached catalog atomically.
/// * **Push** drains the outbox in order. Every mutation carries its client-generated
///   idempotency key, so a resend after a lost response applies once. A stale progress write
///   (412) becomes a conflict showing both positions; it is never retried silently.
actor SyncEngine {
    struct PullReport: Hashable, Sendable {
        var pages = 0
        var upserts = 0
        var deletions = 0
        var didFullResync = false
        var deletedItems: [MediaRef] = []
    }

    struct PushReport: Hashable, Sendable {
        var sent = 0
        var conflicts = 0
        var failed = 0
        /// Set on transport or local storage failure. The remaining changes stay queued.
        var stoppedOnTransientError: String?
        var shouldRetry = false
    }

    private let database: AppDatabase
    private let remote: any RemoteAPI
    private let pageSize: Int
    private let onItemsDeleted: @Sendable ([MediaRef]) async -> Void
    private let onRevoked: @Sendable () async -> Void
    private let onAccountProblem: @Sendable (RemoteAPIError) async -> Void

    init(
        database: AppDatabase,
        remote: any RemoteAPI,
        pageSize: Int = 200,
        onItemsDeleted: @escaping @Sendable ([MediaRef]) async -> Void = { _ in },
        onRevoked: @escaping @Sendable () async -> Void = {},
        onAccountProblem: @escaping @Sendable (RemoteAPIError) async -> Void = { _ in }
    ) {
        self.onAccountProblem = onAccountProblem
        self.database = database
        self.remote = remote
        self.pageSize = pageSize
        self.onItemsDeleted = onItemsDeleted
        self.onRevoked = onRevoked
    }

    /// Push local changes first so the pull reflects them, then pull.
    func sync() async throws -> (push: PushReport, pull: PullReport) {
        let push = await push()
        let pull = try await pull()
        return (push, pull)
    }

    // MARK: Pull

    func pull() async throws -> PullReport {
        var report = PullReport()
        var baseline: Set<MediaRef>?
        do {
            var cursor = try database.value(for: .syncCursor)
            let resuming = cursor != nil
            while true {
                let page = try await fetch(since: cursor)
                if resuming, report.pages == 0, page.isFullSnapshot { throw RemoteAPIError.cursorExpired }
                let deleted = try await database.writer.write { db in
                    try Self.apply(page, in: db)
                }
                report.pages += 1
                report.upserts += page.upserts.count
                report.deletions += page.deletions.count
                report.deletedItems += deleted
                cursor = page.nextCursor
                if !page.hasMore { break }
            }
        } catch RemoteAPIError.cursorExpired {
            baseline = try await database.writer.read { db in try Self.catalogRefs(in: db) }
            report = try await fullResync()
        }
        report.deletedItems += try await pullAccountState()
        // After a resync, only what's still missing once every list is back counts as deleted
        // (books and episodes come from list routes, not the feed).
        if let baseline {
            let after = try await database.writer.read { db in try Self.catalogRefs(in: db) }
            report.deletedItems = baseline.subtracting(after).sorted { $0.description < $1.description }
        }
        if !report.deletedItems.isEmpty {
            await onItemsDeleted(report.deletedItems)
        }
        return report
    }

    /// Positions and lists outside the change feed, reconciled table by table.
    private func pullAccountState() async throws -> [MediaRef] {
        let snapshot: AccountSnapshot
        activePulls += 1
        defer {
            activePulls -= 1
            if activePulls == 0 { sentDuringPull = [] }
        }
        do {
            snapshot = try await remote.fetchAccountState()
        } catch let error as RemoteAPIError {
            try await handleAccountError(error)
            throw error
        }
        // Changes sent while the snapshot was on its way may be missing from it: they count as
        // unsent until the next pull, so a favourite doesn't flicker off and on.
        let sentDuringPull = sentDuringPull
        return try await database.writer.write { db -> [MediaRef] in
            var removed: [MediaRef] = []
            if let books = snapshot.books {
                removed += try Self.replace(Book.self, with: books, kind: .audiobooks, in: db)
            }
            if let shows = snapshot.shows {
                _ = try Self.replace(Show.self, with: shows, kind: nil, in: db)
            }
            if let episodes = snapshot.episodes {
                removed += try Self.replace(Episode.self, with: episodes, kind: .podcasts, in: db)
            }
            if let playlists = snapshot.playlists {
                // Playlists with queued local edits keep their local form until those are sent.
                let pending = try Self.playlistsWithLocalEdits(in: db)
                let incoming = Set(playlists.map(\.id))
                for local in try Playlist.fetchAll(db) where !incoming.contains(local.id) && !pending.contains(local.id) {
                    try local.delete(db)
                }
                for playlist in playlists where !pending.contains(playlist.id) { try playlist.save(db) }
            }
            let edited = try Self.playlistsWithLocalEdits(in: db)
            for (id, playlist) in snapshot.refetchedPlaylists where !edited.contains(id) {
                if let playlist { try playlist.save(db) } else { try db.execute(sql: "DELETE FROM playlist WHERE id = ?", arguments: [id]) }
            }
            if let bookmarks = snapshot.bookmarks {
                // The server's list replaces synced bookmarks; unsent ones and pending deletes stay.
                let pendingDeletes = Set(try OutboxEntry.fetchAll(db).compactMap { entry -> String? in
                    if case .deleteBookmark(let id) = entry.mutation { id } else { nil }
                })
                let listed = Set(bookmarks.map(\.id))
                for record in try BookmarkRecord.fetchAll(db) where record.isSynced && !listed.contains(record.id) {
                    try record.delete(db)
                }
                for record in bookmarks where !pendingDeletes.contains(record.id) {
                    if var existing = try BookmarkRecord.fetchOne(db, key: record.id) {
                        existing.position = record.position
                        existing.note = record.note
                        try existing.update(db)
                    } else {
                        try record.insert(db)
                    }
                }
            }
            if let favorites = snapshot.favorites {
                let pending = Set(try OutboxEntry.filter(Column("coalesceKey").like("favorite:%")).fetchAll(db).compactMap(\.coalesceKey)).union(sentDuringPull)
                func isPending(_ ref: MediaRef) -> Bool {
                    pending.contains(OutboxMutation.setFavorite(ref: ref, isFavorite: true).coalesceKey ?? "")
                }
                for record in try FavoriteRecord.fetchAll(db) {
                    let ref = MediaRef(record.kind, record.itemID)
                    if !favorites.contains(ref), !isPending(ref) { try record.delete(db) }
                }
                for ref in favorites where !isPending(ref) {
                    try FavoriteRecord(kind: ref.kind, itemID: ref.id, createdAt: Date()).insert(db, onConflict: .ignore)
                }
            }
            if let favorites = snapshot.collectionFavorites {
                let pending = Set(try OutboxEntry.filter(Column("coalesceKey").like("favorite:%")).fetchAll(db).compactMap(\.coalesceKey)).union(sentDuringPull)
                func isPending(_ favorite: CollectionFavorite) -> Bool {
                    pending.contains(OutboxMutation.setCollectionFavorite(collection: favorite.collection, id: favorite.id, isFavorite: true).coalesceKey ?? "")
                }
                for record in try CollectionFavoriteRecord.fetchAll(db) where !favorites.contains(record.favorite) && !isPending(record.favorite) {
                    try record.delete(db)
                }
                for favorite in favorites where !isPending(favorite) {
                    try CollectionFavoriteRecord(collection: favorite.collection, itemID: favorite.id, createdAt: Date()).insert(db, onConflict: .ignore)
                }
            }
            for progress in snapshot.progress { try Self.applyServerProgress(progress, in: db) }
            return removed
        }
    }

    /// Makes a table equal to `rows`; returns playable items that disappeared.
    private static func replace<Row: FetchableRecord & PersistableRecord & Identifiable>(
        _ type: Row.Type, with rows: [Row], kind: MediaKind?, in db: Database
    ) throws -> [MediaRef] where Row.ID == String {
        let incoming = Set(rows.map(\.id))
        var removed: [MediaRef] = []
        for id in try String.fetchAll(db, sql: "SELECT id FROM \(Row.databaseTableName)") where !incoming.contains(id) {
            try db.execute(sql: "DELETE FROM \(Row.databaseTableName) WHERE id = ?", arguments: [id])
            if let kind { removed.append(MediaRef(kind, id)) }
        }
        for row in rows { try row.save(db) }
        return removed
    }

    private func handleAccountError(_ error: RemoteAPIError) async throws {
        switch error {
        case .deviceRevoked: await onRevoked()
        case .accountDisabled, .reenrollRequired: await onAccountProblem(error)
        default: break
        }
    }

    private func fullResync() async throws -> PullReport {
        var pages: [ChangePage] = []
        var cursor: String?
        repeat {
            let page = try await fetch(since: cursor)
            pages.append(page)
            cursor = page.nextCursor
        } while pages.last?.hasMore == true

        let snapshot = pages
        let missing = try await database.writer.write { db -> [MediaRef] in
            let before = try Self.catalogRefs(in: db)
            let edited = try Self.playlistsWithLocalEdits(in: db)
            try db.execute(sql: "DELETE FROM playlist WHERE id NOT IN (\(edited.map { _ in "?" }.joined(separator: ",")))", arguments: StatementArguments(Array(edited)))
            for table in ["track", "album", "artist", "episode", "show", "book", "favorite", "collectionFavorite"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            for page in snapshot {
                _ = try Self.apply(page, in: db)
            }
            let after = try Self.catalogRefs(in: db)
            return before.subtracting(after).sorted { $0.description < $1.description }
        }
        return PullReport(
            pages: snapshot.count,
            upserts: snapshot.reduce(0) { $0 + $1.upserts.count },
            deletions: snapshot.reduce(0) { $0 + $1.deletions.count },
            didFullResync: true,
            deletedItems: missing
        )
    }

    private func fetch(since cursor: String?) async throws -> ChangePage {
        do {
            return try await remote.fetchChanges(since: cursor, limit: pageSize)
        } catch let error as RemoteAPIError {
            try await handleAccountError(error)
            throw error
        }
    }

    /// Applies one page and advances the cursor. Returns playable items that were deleted.
    private static func apply(_ page: ChangePage, in db: Database) throws -> [MediaRef] {
        // Playlists with queued or conflicted local edits keep their local form until those
        // are sent (the receipt brings the server's version) or the conflict is resolved.
        let editedPlaylists = try playlistsWithLocalEdits(in: db)
        for entity in page.upserts {
            switch entity {
            case .artist(let value): try value.save(db)
            case .album(let value): try value.save(db)
            case .track(var value):
                if try hasPending(in: db, where: { if case .setRating(.track, let id, _) = $0 { id == value.id } else { false } }),
                   let local = try Track.fetchOne(db, key: value.id) {
                    value.rating = local.rating
                }
                try value.save(db)
            case .playlist(let value):
                guard !editedPlaylists.contains(value.id) else { continue }
                try value.save(db)
            case .show(var value):
                if try hasPending(in: db, where: { if case .setFollowing(let id, _) = $0 { id == value.id } else { false } }),
                   let local = try Show.fetchOne(db, key: value.id) {
                    value.isFollowed = local.isFollowed
                }
                try value.save(db)
            case .episode(var value):
                if try hasPending(in: db, where: { if case .setEpisodeState(let id, _, _, _) = $0 { id == value.id } else { false } }),
                   let local = try Episode.fetchOne(db, key: value.id) {
                    value.isNew = local.isNew
                }
                try value.save(db)
            case .book(let value): try value.save(db)
            case .progress(let value): try applyServerProgress(value, in: db)
            case .favorite(let ref):
                let key = OutboxMutation.setFavorite(ref: ref, isFavorite: true).coalesceKey
                guard try OutboxEntry.filter(Column("coalesceKey") == key).fetchCount(db) == 0 else { continue }
                try FavoriteRecord(kind: ref.kind, itemID: ref.id, createdAt: Date()).insert(db, onConflict: .ignore)
            case .collectionFavorite(let favorite):
                let key = OutboxMutation.setCollectionFavorite(collection: favorite.collection, id: favorite.id, isFavorite: true).coalesceKey
                guard try OutboxEntry.filter(Column("coalesceKey") == key).fetchCount(db) == 0 else { continue }
                try CollectionFavoriteRecord(collection: favorite.collection, itemID: favorite.id, createdAt: Date()).insert(db, onConflict: .ignore)
            case .bookmark(let bookmark):
                let deleting = try OutboxEntry.fetchAll(db).contains { entry in
                    if case .deleteBookmark(let id) = entry.mutation { id == bookmark.id } else { false }
                }
                if !deleting { try bookmark.save(db) }
            case .episodeQueue(let revision, let ids):
                // An unsent local change keeps its own base revision and order; it's sent first.
                let pending = try OutboxEntry.fetchAll(db).contains { if case .replaceEpisodeQueue = $0.mutation { true } else { false } }
                if !pending {
                    try AppDatabase.setValue(revision, for: .episodeQueueRevision, in: db)
                    if try AppDatabase.codable([Episode.ID].self, for: .episodeQueue, in: db) != ids {
                        try AppDatabase.setCodable(ids, for: .episodeQueue, in: db)
                    }
                }
            }
        }
        var deleted: [MediaRef] = []
        for key in page.deletions {
            if key.type == .favorite {
                let parts = key.id.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, let kind = MediaKind(rawValue: parts[0]) else { continue }
                let ref = MediaRef(kind, parts[1])
                let outboxKey = OutboxMutation.setFavorite(ref: ref, isFavorite: false).coalesceKey
                guard try OutboxEntry.filter(Column("coalesceKey") == outboxKey).fetchCount(db) == 0 else { continue }
                try db.execute(sql: "DELETE FROM favorite WHERE kind = ? AND itemID = ?", arguments: [kind.rawValue, ref.id])
                continue
            }
            if key.type == .collectionFavorite {
                let parts = key.id.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2, let collection = MusicCollection(rawValue: parts[0]) else { continue }
                let outboxKey = OutboxMutation.setCollectionFavorite(collection: collection, id: parts[1], isFavorite: false).coalesceKey
                guard try OutboxEntry.filter(Column("coalesceKey") == outboxKey).fetchCount(db) == 0 else { continue }
                try db.execute(sql: "DELETE FROM collectionFavorite WHERE collection = ? AND itemID = ?", arguments: [collection.rawValue, parts[1]])
                continue
            }
            if key.type == .playlist, editedPlaylists.contains(key.id) { continue }
            if key.type == .progress {
                let parts = key.id.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, let kind = MediaKind(rawValue: parts[0]) else { continue }
                let outboxKey = OutboxMutation.setProgress(ref: MediaRef(kind, parts[1]), position: 0, isFinished: false, baseRevision: nil).coalesceKey
                guard try OutboxEntry.filter(Column("coalesceKey") == outboxKey).fetchCount(db) == 0 else { continue }
                try db.execute(sql: "DELETE FROM progress WHERE kind = ? AND itemID = ?", arguments: [kind.rawValue, parts[1]])
                continue
            }
            let table = switch key.type {
            case .progress: "progress"
            case .bookmark: "bookmark"
            case .favorite: "favorite"
            case .collectionFavorite: "collectionFavorite"
            case .artist: "artist"
            case .album: "album"
            case .track: "track"
            case .playlist: "playlist"
            case .show: "show"
            case .episode: "episode"
            case .book: "book"
            }
            try db.execute(sql: "DELETE FROM \(table) WHERE id = ?", arguments: [key.id])
            if let ref = key.mediaRef { deleted.append(ref) }
        }
        try AppDatabase.setValue(page.nextCursor, for: .syncCursor, in: db)
        return deleted
    }

    /// Whether an unsent (or conflicted) local write matches; its value wins over the feed's
    /// until it's sent.
    private static func hasPending(in db: Database, where match: (OutboxMutation) -> Bool) throws -> Bool {
        try OutboxEntry.filter(Column("state") != OutboxState.failed.rawValue).fetchAll(db).contains { match($0.mutation) }
    }

    static func playlistsWithLocalEdits(in db: Database) throws -> Set<Playlist.ID> {
        Set(try OutboxEntry.fetchAll(db).filter { $0.state != .failed || $0.mutation.isCreation }.compactMap(\.mutation.playlistID))
    }

    /// A server position replaces the local one unless this device has an unsent or
    /// conflicted write for the item; that write's base revision decides at push time.
    private static func applyServerProgress(_ progress: PlaybackProgress, in db: Database) throws {
        let key = OutboxMutation.setProgress(ref: progress.ref, position: 0, isFinished: false, baseRevision: nil).coalesceKey
        let hasLocalWrite = try OutboxEntry.filter(Column("coalesceKey") == key).fetchCount(db) > 0
        guard !hasLocalWrite else { return }
        try ProgressRecord(progress).save(db)
    }

    private static func catalogRefs(in db: Database) throws -> Set<MediaRef> {
        var refs = Set<MediaRef>()
        for (table, kind) in [("track", MediaKind.music), ("episode", .podcasts), ("book", .audiobooks)] {
            for id in try String.fetchAll(db, sql: "SELECT id FROM \(table)") {
                refs.insert(MediaRef(kind, id))
            }
        }
        return refs
    }

    // MARK: Push

    private var activePush: Task<PushReport, Never>?

    func push() async -> PushReport {
        // A foreground refresh can overlap the outbox watcher during an await.
        if let activePush { return await activePush.value }
        let task = Task { await self.drainOutbox() }
        activePush = task
        defer { activePush = nil }
        return await task.value
    }

    private func drainOutbox() async -> PushReport {
        var report = PushReport()
        var blockedKeys: Set<String>
        do {
            blockedKeys = try await database.writer.read { db in
                let unresolved = try OutboxEntry.filter(Column("state") != OutboxState.pending.rawValue).fetchAll(db)
                return Set(unresolved.filter { $0.state == .conflicted || $0.mutation.isCreation }.compactMap(\.mutation.serialKey))
            }
        } catch {
            report.stoppedOnTransientError = "Couldn’t read pending changes on this iPhone."
            report.shouldRetry = true
            return report
        }
        var lastSequence = 0

        while true {
            let next: OutboxEntry?
            let blocked = blockedKeys
            let after = lastSequence
            do {
                next = try await database.writer.write { db -> OutboxEntry? in
                    // Walk the (state, sequence) index only until an eligible row
                    // is found. Release the read cursor before updating that row.
                    let next = try { () -> OutboxEntry? in
                        let rows = try OutboxEntry
                            .filter(Column("state") == OutboxState.pending.rawValue && Column("sequence") > after)
                            .order(Column("sequence"))
                            .fetchCursor(db)
                        while let row = try rows.next() {
                            if let key = row.mutation.serialKey, blocked.contains(key) { continue }
                            return row
                        }
                        return nil
                    }()
                    guard var entry = next else { return nil }
                    // Count the attempt before sending: from now on the server may have seen
                    // this key, so its payload must never be coalesced or changed.
                    entry.attempts += 1
                    try entry.update(db)
                    return entry
                }
            } catch {
                report.stoppedOnTransientError = "Couldn’t save sync progress on this iPhone."
                report.shouldRetry = true
                return report
            }
            guard let entry = next else { break }
            lastSequence = entry.sequence

            do {
                do {
                    let receipt = try await send(entry)
                    try await database.writer.write { db in try Self.acknowledge(entry, receipt: receipt, in: db) }
                    if activePulls > 0, let key = entry.coalesceKey { sentDuringPull.insert(key) }
                    report.sent += 1
                } catch let error as RemoteAPIError {
                    switch error {
                    case .preconditionFailed(let server):
                        try await database.writer.write { db in try Self.markConflicted(entry, server: server, in: db) }
                        if let key = entry.mutation.serialKey { blockedKeys.insert(key) }
                        report.conflicts += 1
                    case .staleRevision(let current):
                        // A playlist or queue changed elsewhere. Later edits to it wait behind this
                        // one until the listener retries (rebased) or discards it.
                        try await database.writer.write { db in
                            try db.execute(sql: "UPDATE outbox SET state = ?, conflictRevision = ?, lastError = ? WHERE id = ?",
                                           arguments: [OutboxState.conflicted.rawValue, current, "stale_revision", entry.id])
                        }
                        if let key = entry.mutation.serialKey { blockedKeys.insert(key) }
                        report.conflicts += 1
                    case .transient(let message):
                        try await database.writer.write { db in
                            try db.execute(sql: "UPDATE outbox SET lastError = ? WHERE id = ?", arguments: [message, entry.id])
                        }
                        report.stoppedOnTransientError = message
                        report.shouldRetry = true
                        return report
                    case .unauthorized:
                        report.stoppedOnTransientError = "unauthorized"
                        return report
                    case .accountDisabled, .reenrollRequired:
                        await onAccountProblem(error)
                        report.stoppedOnTransientError = String(describing: error)
                        return report
                    case .deviceRevoked:
                        await onRevoked()
                        report.stoppedOnTransientError = "revoked"
                        return report
                    case .notFound, .rejected, .cursorExpired:
                        try await database.writer.write { db in
                            try db.execute(sql: "UPDATE outbox SET state = ?, lastError = ? WHERE id = ?",
                                           arguments: [OutboxState.failed.rawValue, String(describing: error), entry.id])
                        }
                        if entry.mutation.isCreation, let key = entry.mutation.serialKey { blockedKeys.insert(key) }
                        report.failed += 1
                    }
                }
            } catch {
                report.stoppedOnTransientError = "Couldn’t save sync progress on this iPhone."
                report.shouldRetry = true
                return report
            }
        }
        return report
    }

    private func send(_ entry: OutboxEntry) async throws -> MutationReceipt {
        guard entry.mutation.isCreation else {
            return try await remote.send(entry.mutation, idempotencyKey: entry.id)
        }
        let request: CreationRequest
        if let saved = try await database.writer.read({ db in try CreationRequest.fetchOne(db, key: entry.id) }) {
            request = saved
        } else {
            // Rows already attempted before migration could only have used the
            // original endpoint. The enqueue time bounds their journal age.
            let first = entry.attempts == 1
            let started = first ? Date() : entry.createdAt
            if !first { try Self.requireReplayWindow(since: started) }
            let body = try await remote.prepareBookmark(entry.mutation)
            request = try await database.writer.write { db in
                let account = try AppDatabase.codable(ServerAccount.self, for: .account, in: db)
                let prepared = CreationRequest(id: entry.id, durable: first && account?.durableCreates == true,
                                               firstAttempt: started, bookmark: body)
                try prepared.insert(db)
                return prepared
            }
        }
        // Never fall back from a durable POST after a downgrade. A matching
        // title, track list, label or position cannot establish ownership.
        if !request.durable { try Self.requireReplayWindow(since: request.firstAttempt) }
        let receipt = try await remote.sendCreation(entry.mutation, request: request)
        guard let id = receipt.createdID, !id.isEmpty, !id.hasPrefix("local-"),
              receipt.playlist == nil || receipt.playlist?.id == id else {
            throw RemoteAPIError.transient("The server did not confirm the created item’s identity.")
        }
        return receipt
    }

    private static func requireReplayWindow(since start: Date) throws {
        guard (0..<(45 * 86_400)).contains(Date().timeIntervalSince(start)) else {
            throw RemoteAPIError.rejected(status: 409, code: "ambiguous_offline_create")
        }
    }

    /// Account-state pulls in progress, and the coalesce keys of changes sent meanwhile.
    private var activePulls = 0
    private var sentDuringPull = Set<String>()

    private static func acknowledge(_ entry: OutboxEntry, receipt: MutationReceipt, in db: Database) throws {
        try entry.delete(db)
        try acknowledgePlaylistAndQueue(entry.mutation, receipt: receipt, in: db)
        guard case .setProgress(let ref, _, _, let base) = entry.mutation, let revision = receipt.newRevision else { return }
        try db.execute(sql: "UPDATE progress SET serverRevision = ? WHERE kind = ? AND itemID = ?",
                       arguments: [revision, ref.kind.rawValue, ref.id])
        // Later writes for the same item were based on the revision this one replaced; they
        // build on it, so move them onto the new revision (writes are serialized per item).
        let followers = try OutboxEntry
            .filter(Column("coalesceKey") == entry.coalesceKey && Column("state") == OutboxState.pending.rawValue)
            .order(Column("sequence"))
            .fetchAll(db)
        for var follower in followers {
            guard case .setProgress(_, _, _, let followerBase) = follower.mutation, followerBase == base else { continue }
            follower.mutation = follower.mutation.rebased(to: revision)
            try follower.update(db)
        }
    }

    private static func acknowledgePlaylistAndQueue(_ mutation: OutboxMutation, receipt: MutationReceipt, in db: Database) throws {
        switch mutation {
        case .createPlaylist(let localID, _, _):
            guard let serverID = receipt.createdID ?? receipt.playlist?.id else { return }
            try db.execute(sql: "DELETE FROM playlist WHERE id = ?", arguments: [localID])
            if let playlist = receipt.playlist { try playlist.save(db) }
            // Queued edits addressed to the local id now go to the server's.
            for var follower in try OutboxEntry.filter(Column("state") != OutboxState.failed.rawValue).fetchAll(db)
            where follower.mutation.playlistID == localID {
                follower.mutation = follower.mutation.replacingPlaylistID(localID, with: serverID)
                try follower.update(db)
            }
        case .deletePlaylist(let id):
            try db.execute(sql: "DELETE FROM playlist WHERE id = ?", arguments: [id])
        case .addToPlaylist, .renamePlaylist, .removeFromPlaylist, .reorderPlaylist, .movePlaylistEntry:
            if let playlist = receipt.playlist {
                try playlist.save(db)
            } else if let revision = receipt.newRevision, let id = mutation.playlistID {
                try db.execute(sql: "UPDATE playlist SET revision = ? WHERE id = ?", arguments: [revision, id])
            }
        case .createBookmark(_, _, _, let localID?):
            guard let serverID = receipt.createdID else { return }
            if try BookmarkRecord.exists(db, key: serverID) {
                _ = try BookmarkRecord.deleteOne(db, key: localID)
            } else {
                try db.execute(sql: "UPDATE bookmark SET id = ? WHERE id = ?", arguments: [serverID, localID])
            }
            // A delete queued while the create was in flight now names the server's bookmark.
            for var follower in try OutboxEntry.fetchAll(db) {
                guard case .deleteBookmark(let id) = follower.mutation, id == localID else { continue }
                follower.mutation = .deleteBookmark(id: serverID)
                try follower.update(db)
            }
        case .replaceEpisodeQueue:
            try AppDatabase.setValue(receipt.newRevision, for: .episodeQueueRevision, in: db)
        case .replaceMusicQueue:
            try AppDatabase.setValue(receipt.newRevision, for: .musicQueueRevision, in: db)
        default:
            break
        }
    }

    private static func markConflicted(_ entry: OutboxEntry, server: ServerProgress, in db: Database) throws {
        var conflicted = entry
        // Fold any newer unsent writes for the same item into the conflict's local side.
        let newer = try OutboxEntry
            .filter(Column("coalesceKey") == entry.coalesceKey && Column("state") == OutboxState.pending.rawValue
                    && Column("sequence") > entry.sequence)
            .order(Column("sequence"))
            .fetchAll(db)
        if let latest = newer.last {
            conflicted.mutation = latest.mutation.preservingBaseRevision(of: entry.mutation)
        }
        for older in newer { try older.delete(db) }
        conflicted.state = .conflicted
        conflicted.conflictPosition = server.position
        conflicted.conflictIsFinished = server.isFinished
        conflicted.conflictRevision = server.revision
        try conflicted.update(db)
    }
}
