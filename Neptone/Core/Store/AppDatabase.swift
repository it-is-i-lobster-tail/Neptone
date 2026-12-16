import Foundation
import GRDB

// Why GRDB rather than SwiftData:
// * Records are plain `Sendable` structs and `DatabasePool` is `Sendable`, so actors and
//   repositories share the store under Swift 6 strict concurrency without `@ModelActor`
//   plumbing or non-Sendable `@Model` reference types crossing isolation domains.
// * The outbox needs exact transactional semantics (write position + enqueue mutation +
//   coalesce, atomically) and the sync engine must apply a change-feed page and its cursor in
//   one transaction. Plain SQL transactions make that explicit; SwiftData autosave does not.
// * Explicit, numbered migrations that are unit-testable step by step, WAL, and control of
//   the database file's protection class — none of which SwiftData exposes.

/// The on-device database: catalog cache for all three kinds, listening state, downloads,
/// the sync cursor and the outbox of unsent mutations.
final class AppDatabase: Sendable {
    let writer: any DatabaseWriter
    /// True when this open created the database file: a fresh install (or a reinstall, since
    /// the Keychain outlives the app's files).
    let isNewlyCreated: Bool

    enum OpenError: Error, Equatable, LocalizedError {
        /// The file has migrations this build doesn't know: it was written by a newer version.
        /// Nothing is migrated or modified; the user must update the app.
        case createdByNewerVersion(unknownMigrations: [String])

        var errorDescription: String? {
            switch self {
            case .createdByNewerVersion:
                "Your library was saved by a newer version of Neptone. Update Neptone to open it; nothing has been changed."
            }
        }
    }

    /// Opens the shared database file, applying migrations.
    ///
    /// The directory and every SQLite file (main, `-wal`, `-shm`) use
    /// `completeUntilFirstUserAuthentication`: background audio and sync must keep working
    /// while the phone is locked, which `complete`/`completeUnlessOpen` would break (WAL files
    /// are created and reopened while locked).
    static func openShared(directory: URL? = nil) throws -> AppDatabase {
        let fileManager = FileManager.default
        let folder = try directory ?? fileManager
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Neptone", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.protect(folder)

        let url = folder.appending(path: "neptone.sqlite")
        let existed = fileManager.fileExists(atPath: url.path)
        var configuration = Self.configuration()
        configuration.prepareDatabase { db in
            // Applied each time a connection opens, so files SQLite recreates stay protected.
            for suffix in ["", "-wal", "-shm"] {
                let path = url.path + suffix
                if FileManager.default.fileExists(atPath: path) {
                    try? FileManager.default.setAttributes(
                        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                        ofItemAtPath: path
                    )
                }
            }
            _ = db
        }
        // DatabasePool always runs in WAL mode.
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        return try AppDatabase(pool, isNewlyCreated: !existed)
    }

    /// An in-memory database for tests and previews.
    static func inMemory(migratingUpTo target: String? = nil) throws -> AppDatabase {
        try AppDatabase(DatabaseQueue(configuration: configuration()), migrateUpTo: target)
    }

    init(_ writer: any DatabaseWriter, migrateUpTo target: String? = nil, isNewlyCreated: Bool = false) throws {
        self.writer = writer
        self.isNewlyCreated = isNewlyCreated
        // Downgrade guard: never run an older migrator over a newer schema.
        let unknown = try writer.read { db -> [String] in
            guard try db.tableExists("grdb_migrations") else { return [] }
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
            return applied.filter { !Self.migrationIdentifiers.contains($0) }.sorted()
        }
        guard unknown.isEmpty else { throw OpenError.createdByNewerVersion(unknownMigrations: unknown) }
        if let target {
            try Self.migrator.migrate(writer, upTo: target)
        } else {
            try Self.migrator.migrate(writer)
        }
    }

    static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(5)
        configuration.label = "Neptone"
        return configuration
    }

    private static func protect(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    // MARK: Migrations

    static let migrationIdentifiers = ["v1-catalog-listening", "v2-downloads-outbox", "v3-server-contract", "v4-download-groups", "v5-collection-favorites", "v6-track-ratings", "v7-no-offline-limit", "v8-outbox-drain", "v9-creation-requests", "v10-public-podcast-downloads"]

    /// Migrations are append-only. Never edit a shipped migration; add a new one.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        // Never drop user data silently, even in debug builds.
        migrator.eraseDatabaseOnSchemaChange = false

        migrator.registerMigration("v1-catalog-listening") { db in
            try db.create(table: "artist") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("artwork", .jsonText)
            }
            try db.create(table: "album") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("artistID", .text).notNull().indexed()
                t.column("artistName", .text).notNull()
                t.column("artwork", .jsonText)
                t.column("releaseOrder", .integer).notNull().defaults(to: 0)
            }
            try db.create(table: "track") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("artistID", .text).notNull().indexed()
                t.column("artistName", .text).notNull()
                t.column("albumID", .text).indexed()
                t.column("albumTitle", .text)
                t.column("trackNumber", .integer).notNull()
                t.column("discNumber", .integer).notNull().defaults(to: 1)
                t.column("duration", .double).notNull()
                t.column("audioVersion", .text).notNull()
                t.column("artwork", .jsonText)
                t.column("releaseOrder", .integer).notNull().defaults(to: 0)
            }
            try db.create(table: "playlist") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("trackIDs", .jsonText).notNull()
                t.column("revision", .integer)
            }
            try db.create(table: "show") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("author", .text)
                t.column("artwork", .jsonText)
            }
            try db.create(table: "episode") { t in
                t.primaryKey("id", .text)
                t.column("showID", .text).notNull().indexed()
                t.column("showTitle", .text).notNull()
                t.column("title", .text).notNull()
                t.column("number", .integer).notNull()
                t.column("publishedOrder", .integer).notNull()
                t.column("duration", .double).notNull()
                t.column("audioVersion", .text).notNull()
                t.column("artwork", .jsonText)
                t.column("isNew", .boolean).notNull()
            }
            try db.create(table: "book") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("authors", .jsonText).notNull()
                t.column("narrators", .jsonText).notNull()
                t.column("series", .jsonText)
                t.column("artwork", .jsonText)
                t.column("wideArtwork", .jsonText)
                t.column("duration", .double).notNull()
                t.column("audioVersion", .text).notNull()
                t.column("chapters", .jsonText).notNull()
                t.column("tracks", .jsonText).notNull()
                t.column("releaseOrder", .integer).notNull()
                t.column("isNew", .boolean).notNull()
            }
            try db.create(table: "progress") { t in
                t.column("kind", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("position", .double).notNull()
                t.column("isFinished", .boolean).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("serverRevision", .integer)
                t.primaryKey(["kind", "itemID"])
            }
            try db.create(table: "favorite") { t in
                t.column("kind", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.primaryKey(["kind", "itemID"])
            }
            try db.create(table: "queueEntry") { t in
                t.primaryKey("position", .integer)
                t.column("kind", .text).notNull()
                t.column("itemID", .text).notNull()
            }
            try db.create(table: "recent") { t in
                t.column("kind", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("listenedAt", .datetime).notNull()
                t.primaryKey(["kind", "itemID"])
            }
            try db.create(table: "keyValue") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
        }

        migrator.registerMigration("v2-downloads-outbox") { db in
            try db.create(table: "download") { t in
                t.column("kind", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("title", .text).notNull()
                t.column("profile", .text).notNull()
                t.column("state", .text).notNull().indexed()
                t.column("audioVersion", .text).notNull()
                t.column("expectedDigest", .text)
                t.column("totalBytes", .integer)
                t.column("receivedBytes", .integer).notNull().defaults(to: 0)
                t.column("contentType", .text)
                t.column("fileName", .text).notNull().unique()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("failureReason", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.primaryKey(["kind", "itemID"])
            }
            try db.create(table: "outbox") { t in
                // The client-generated idempotency key (UUID) sent with the mutation.
                t.primaryKey("id", .blob)
                t.column("sequence", .integer).notNull().unique()
                t.column("mutation", .jsonText).notNull()
                // Mutations sharing a key may be coalesced while unsent (e.g. one book's position).
                t.column("coalesceKey", .text).indexed()
                t.column("state", .text).notNull().indexed()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("lastError", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("conflictPosition", .double)
                t.column("conflictIsFinished", .boolean)
                t.column("conflictRevision", .integer)
            }
        }
        // NeptoneD's contract: revisions are 32-hex strings (TEXT, never numeric affinity),
        // playlists address entries, episodes carry their edition, follows and availability.
        // No real server ever produced the integer revisions or old outbox payloads, so they
        // are dropped and the next sync starts from a full snapshot.
        migrator.registerMigration("v3-server-contract") { db in
            try db.execute(sql: "DELETE FROM outbox")
            try db.alter(table: "outbox") { t in
                t.drop(column: "conflictRevision")
                t.add(column: "conflictRevision", .text)
            }
            try db.alter(table: "progress") { t in
                t.drop(column: "serverRevision")
                t.add(column: "serverRevision", .text)
            }
            try db.alter(table: "playlist") { t in
                t.drop(column: "revision")
                t.add(column: "revision", .text)
                t.add(column: "entryIDs", .jsonText).notNull().defaults(to: "[]")
            }
            try db.alter(table: "show") { t in
                t.add(column: "isFollowed", .boolean).notNull().defaults(to: false)
            }
            try db.alter(table: "episode") { t in
                t.add(column: "editionID", .text)
                t.add(column: "isAvailable", .boolean).notNull().defaults(to: true)
            }
            try db.alter(table: "book") { t in
                t.add(column: "isAvailable", .boolean).notNull().defaults(to: true)
            }
            try db.create(table: "bookmark") { t in
                t.primaryKey("id", .text)
                t.column("kind", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("position", .double).notNull()
                t.column("note", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.execute(sql: "DELETE FROM keyValue WHERE key = 'syncCursor'")
        }

        migrator.registerMigration("v4-download-groups") { db in
            try db.alter(table: "download") { t in
                t.add(column: "groupKind", .text)
                t.add(column: "groupID", .text)
                t.add(column: "groupRevision", .text)
                t.add(column: "partCount", .integer).notNull().defaults(to: 0)
            }
        }

        migrator.registerMigration("v5-collection-favorites") { db in
            try db.create(table: "collectionFavorite") { t in
                t.column("collection", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.primaryKey(["collection", "itemID"])
            }
        }

        migrator.registerMigration("v6-track-ratings") { db in
            try db.alter(table: "track") { t in
                t.add(column: "rating", .integer)
            }
        }

        // Downloads no longer expire offline: forget the clock state the 30-day rule kept.
        migrator.registerMigration("v7-no-offline-limit") { db in
            try db.execute(sql: "DELETE FROM keyValue WHERE key = 'offlineClock'")
        }

        migrator.registerMigration("v8-outbox-drain") { db in
            try db.create(index: "outbox_pending_sequence", on: "outbox", columns: ["state", "sequence"])
        }
        migrator.registerMigration("v9-creation-requests") { db in
            try db.create(table: "creationRequest") { t in
                t.primaryKey("id", .blob).references("outbox", onDelete: .cascade)
                t.column("durable", .boolean).notNull()
                t.column("firstAttempt", .datetime).notNull()
                t.column("bookmark", .blob)
            }
        }
        migrator.registerMigration("v10-public-podcast-downloads") { db in
            try db.alter(table: "download") { $0.add(column: "publicPodcast", .blob) }
        }
        return migrator
    }

    // MARK: Observation

    /// Pings whenever a committed transaction touches any of `tables`.
    func changes(tracking tables: [String]) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = DatabaseRegionObservation(tracking: tables.map { Table($0) })
        let cancellable = observation.start(
            in: writer,
            onError: { _ in continuation.finish() },
            onChange: { _ in continuation.yield() }
        )
        continuation.onTermination = { _ in cancellable.cancel() }
        return stream
    }
}

// MARK: Key-value

extension AppDatabase {
    enum Key: String {
        case syncCursor
        case account
        /// `disabled` or `reenroll` while the account can't be used; nil when active.
        case accountStatus
        /// Episodes published after this are auto-download candidates.
        case autoDownloadCheckpoint
        case downloadSettings
        /// `HomeSnapshot` (JSON) from `GET /v1/me/home`.
        case home
        /// Episode and music queue revisions (`If-Match` for `PUT /me/queue`, `/me/music-queue`).
        case episodeQueueRevision
        case musicQueueRevision
        /// Podcast Up Next (JSON array of episode ids): the server's `episode_queue`, or this
        /// device's newer version while that is being sent.
        case episodeQueue
        /// The music queue last queued for `PUT /me/music-queue` (JSON array of track ids).
        case musicQueue
        /// `GET /me/inbox` episode ids (JSON array), for New Episodes offline.
        case episodeInbox
        /// `PlaybackQuality` (JSON): streaming quality choices.
        case playbackQuality
        /// Sync kinds the change feed has been seen to carry (JSON array). Kinds listed here
        /// come from the feed; the rest are reconciled from their list routes.
        case feedKinds
        /// Kinds `/v1/me` features say the feed carries but which a full snapshot left out while
        /// their list route had items (an older server): reconciled from the lists.
        case listOnlyKinds
        /// Set while a full snapshot is being applied; the next account-state pull probes the
        /// lists of feature-detected kinds the snapshot didn't deliver.
        case snapshotProbe
        /// `ServerReachability` (JSON): the last attempt to reach the server and how it went.
        case serverReachability
    }

    func value(for key: Key) throws -> String? {
        try writer.read { db in try String.fetchOne(db, sql: "SELECT value FROM keyValue WHERE key = ?", arguments: [key.rawValue]) }
    }

    func setValue(_ value: String?, for key: Key) throws {
        try writer.write { db in try Self.setValue(value, for: key, in: db) }
    }

    static func value(for key: Key, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM keyValue WHERE key = ?", arguments: [key.rawValue])
    }

    static func setValue(_ value: String?, for key: Key, in db: Database) throws {
        if let value {
            try db.execute(sql: "INSERT INTO keyValue (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           arguments: [key.rawValue, value])
        } else {
            try db.execute(sql: "DELETE FROM keyValue WHERE key = ?", arguments: [key.rawValue])
        }
    }

    static func codable<T: Decodable>(_ type: T.Type, for key: Key, in db: Database) throws -> T? {
        guard let text = try String.fetchOne(db, sql: "SELECT value FROM keyValue WHERE key = ?", arguments: [key.rawValue]) else { return nil }
        return try JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    static func setCodable<T: Encodable>(_ value: T?, for key: Key, in db: Database) throws {
        let text = try value.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try setValue(text, for: key, in: db)
    }

    func codable<T: Decodable>(_ type: T.Type, for key: Key) throws -> T? {
        guard let text = try value(for: key) else { return nil }
        return try JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    func setCodable<T: Encodable>(_ value: T?, for key: Key) throws {
        let text = try value.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try setValue(text, for: key)
    }
}

// MARK: Erasure

extension AppDatabase {
    /// Removes everything tied to the signed-in account: catalog cache, listening state,
    /// unsent mutations, the sync cursor, server reachability, the auto-download checkpoint
    /// and the shows left out of auto-download. Quality and cellular preferences stay.
    /// Download files are erased by the download manager.
    func eraseAccountContent() throws {
        try writer.write { db in
            for table in ["playlist", "track", "album", "artist", "episode", "show", "book",
                          "progress", "favorite", "collectionFavorite", "queueEntry", "recent", "outbox", "bookmark"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            for key in [Key.syncCursor, .home, .episodeQueueRevision, .musicQueueRevision, .feedKinds,
                        .listOnlyKinds, .snapshotProbe, .episodeQueue, .musicQueue, .episodeInbox,
                        .serverReachability, .autoDownloadCheckpoint] {
                try Self.setValue(nil, for: key, in: db)
            }
            // Show ids belong to the account; the rest of the download settings are the listener's.
            if let text = try String.fetchOne(db, sql: "SELECT value FROM keyValue WHERE key = ?", arguments: [Key.downloadSettings.rawValue]),
               var settings = try? JSONDecoder().decode(DownloadSettings.self, from: Data(text.utf8)),
               !settings.autoDownloadExcludedShows.isEmpty {
                settings.autoDownloadExcludedShows = []
                try Self.setValue(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self), for: .downloadSettings, in: db)
            }
        }
    }
}

// MARK: Inspection (diagnostics and tests)

extension AppDatabase {
    func migrateToLatest() throws {
        try Self.migrator.migrate(writer)
    }

    func appliedMigrations() throws -> [String] {
        try writer.read { db in try Self.migrator.appliedMigrations(db) }
    }

    func tableNames() throws -> Set<String> {
        try writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%'"))
        }
    }

    func journalMode() throws -> String {
        try writer.read { db in try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? "" }
    }

    func outboxEntries() throws -> [OutboxEntry] {
        try writer.read { db in try OutboxEntry.order(Column("sequence")).fetchAll(db) }
    }

    func saveCatalog(_ entities: [CatalogEntity]) throws {
        try writer.write { db in
            for entity in entities {
                switch entity {
                case .artist(let value): try value.save(db)
                case .album(let value): try value.save(db)
                case .track(let value): try value.save(db)
                case .playlist(let value): try value.save(db)
                case .show(let value): try value.save(db)
                case .episode(let value): try value.save(db)
                case .book(let value): try value.save(db)
                case .progress(let value): try ProgressRecord(value).save(db)
                case .favorite(let ref):
                    try FavoriteRecord(kind: ref.kind, itemID: ref.id, createdAt: Date()).insert(db, onConflict: .ignore)
                case .collectionFavorite(let favorite):
                    try CollectionFavoriteRecord(collection: favorite.collection, itemID: favorite.id, createdAt: Date()).insert(db, onConflict: .ignore)
                case .bookmark(let bookmark): try bookmark.save(db)
                case .episodeQueue(let revision, let ids):
                    try Self.setValue(revision, for: .episodeQueueRevision, in: db)
                    try Self.setCodable(ids, for: .episodeQueue, in: db)
                }
            }
        }
    }
}
