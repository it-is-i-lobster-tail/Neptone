import Foundation
import GRDB

// Catalog domain models are stored as-is; nested values (artwork, chapters, file segments)
// become JSON columns.

extension MediaKind: DatabaseValueConvertible {}
extension AudioProfile: DatabaseValueConvertible {
    var databaseValue: DatabaseValue { rawValue.databaseValue }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> AudioProfile? {
        String.fromDatabaseValue(dbValue).map { AudioProfile($0) }
    }
}
extension DownloadState: DatabaseValueConvertible {}
extension DownloadGroup.Kind: DatabaseValueConvertible {}

extension Artist: FetchableRecord, PersistableRecord { static let databaseTableName = "artist" }
extension Album: FetchableRecord, PersistableRecord { static let databaseTableName = "album" }
extension Track: FetchableRecord, PersistableRecord { static let databaseTableName = "track" }
extension Playlist: FetchableRecord, PersistableRecord { static let databaseTableName = "playlist" }
extension Show: FetchableRecord, PersistableRecord { static let databaseTableName = "show" }
extension Episode: FetchableRecord, PersistableRecord { static let databaseTableName = "episode" }
extension Book: FetchableRecord, PersistableRecord { static let databaseTableName = "book" }

struct ProgressRecord: Codable, FetchableRecord, PersistableRecord, Hashable {
    static let databaseTableName = "progress"
    var kind: MediaKind
    var itemID: String
    var position: TimeInterval
    var isFinished: Bool
    var updatedAt: Date
    var serverRevision: Revision?

    init(_ progress: PlaybackProgress) {
        kind = progress.ref.kind
        itemID = progress.ref.id
        position = progress.position
        isFinished = progress.isFinished
        updatedAt = progress.updatedAt
        serverRevision = progress.serverRevision
    }

    var progress: PlaybackProgress {
        PlaybackProgress(ref: MediaRef(kind, itemID), position: position, isFinished: isFinished,
                         updatedAt: updatedAt, serverRevision: serverRevision)
    }
}

struct FavoriteRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "favorite"
    var kind: MediaKind
    var itemID: String
    var createdAt: Date
}

struct QueueEntryRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "queueEntry"
    var position: Int
    var kind: MediaKind
    var itemID: String
}

struct DownloadRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "download"
    var kind: MediaKind
    var itemID: String
    var title: String
    var profile: AudioProfile
    var state: DownloadState
    var audioVersion: String
    var expectedDigest: String?
    var totalBytes: Int64?
    var receivedBytes: Int64
    var contentType: String?
    var fileName: String
    var attempts: Int
    var failureReason: String?
    var createdAt: Date
    var updatedAt: Date
    var groupKind: DownloadGroup.Kind?
    var groupID: String?
    var groupRevision: String?
    var partCount: Int
    var publicPodcast: Data?

    init(_ record: DownloadRecord) {
        kind = record.ref.kind
        itemID = record.ref.id
        title = record.title
        profile = record.profile
        state = record.state
        audioVersion = record.audioVersion
        expectedDigest = record.expectedDigest
        totalBytes = record.totalBytes
        receivedBytes = record.receivedBytes
        contentType = record.contentType
        fileName = record.fileName
        attempts = record.attempts
        failureReason = record.failureReason
        createdAt = record.createdAt
        updatedAt = record.updatedAt
        groupKind = record.group?.kind
        groupID = record.group?.id
        groupRevision = record.group?.revision
        partCount = record.partCount
        publicPodcast = record.publicPodcast.flatMap { try? JSONEncoder().encode($0) }
    }

    var record: DownloadRecord {
        DownloadRecord(ref: MediaRef(kind, itemID), title: title, profile: profile, state: state,
                       audioVersion: audioVersion, expectedDigest: expectedDigest, totalBytes: totalBytes,
                       receivedBytes: receivedBytes, contentType: contentType, fileName: fileName,
                       attempts: attempts, failureReason: failureReason, createdAt: createdAt, updatedAt: updatedAt,
                       group: groupKind.flatMap { kind in groupID.map { DownloadGroup(kind: kind, id: $0, revision: groupRevision) } },
                       partCount: partCount,
                       publicPodcast: publicPodcast.flatMap { try? JSONDecoder().decode(PublicPodcastLibraryEpisode.self, from: $0) })
    }
}

// MARK: Outbox

/// A change made on this device that the server hasn't acknowledged yet.
/// A listener action queued for NeptoneD. Each maps to exactly one API operation and is sent
/// with its entry's idempotency key; see `LiveRemoteAPI.send`.
enum OutboxMutation: Hashable, Sendable, Codable {
    /// Book or episode position (`PUT /me/progress/{id}`, `PUT /me/episodes/{id}/progress`).
    /// Conditional on `baseRevision` (nil means "create": `If-None-Match: *`).
    case setProgress(ref: MediaRef, position: TimeInterval, isFinished: Bool, baseRevision: Revision?)
    /// Appends tracks (`POST /me/playlists/{id}/items`, `If-Match` the playlist's revision).
    case addToPlaylist(playlistID: Playlist.ID, trackID: Track.ID)
    /// `PUT`/`DELETE /me/favourites/{kind}/{id}` for a playable item.
    case setFavorite(ref: MediaRef, isFavorite: Bool)
    /// Favourite an album or artist.
    case setCollectionFavorite(collection: MusicCollection, id: String, isFavorite: Bool)
    /// `PUT /me/ratings/{kind}/{id}`; nil clears.
    case setRating(target: RatingTarget, id: String, stars: Int?)
    /// `POST /me/playlists` (`If-None-Match: *`). `localID` names the playlist until the server
    /// assigns its id; queued edits that use `localID` are moved to the server id.
    case createPlaylist(localID: Playlist.ID, name: String, trackIDs: [Track.ID])
    case renamePlaylist(playlistID: Playlist.ID, name: String)
    case deletePlaylist(playlistID: Playlist.ID)
    /// `POST /me/playlists/{id}/items/remove` by entry id.
    case removeFromPlaylist(playlistID: Playlist.ID, entryIDs: [String])
    /// `PUT /me/playlists/{id}/items/order`: every entry id, in the new order.
    case reorderPlaylist(playlistID: Playlist.ID, entryIDs: [String])
    /// `POST /me/playlists/{id}/items/move`: one entry to just before or after another (a drag).
    case movePlaylistEntry(playlistID: Playlist.ID, entryID: String, before: String?, after: String?)
    /// `PATCH /me/episodes/{id}`.
    case setEpisodeState(episodeID: Episode.ID, read: Bool?, pinned: Bool?, completed: Bool?)
    /// `PUT`/`DELETE /me/follows/{id}`.
    case setFollowing(showID: Show.ID, isFollowing: Bool)
    /// `PUT /me/queue` (episodes) with the queue revision last seen.
    case replaceEpisodeQueue(episodeIDs: [Episode.ID], baseRevision: Revision?)
    /// `PUT /me/music-queue`.
    case replaceMusicQueue(trackIDs: [Track.ID], currentIndex: Int, positionMs: Int64, baseRevision: Revision?)
    /// `POST /me/bookmarks`. `localID` names the bookmark until the server assigns its id.
    case createBookmark(ref: MediaRef, position: TimeInterval, note: String, localID: String? = nil)
    /// `DELETE /me/bookmarks/{id}`.
    case deleteBookmark(id: String)
    /// `POST /me/plays`; `playID` de-duplicates on the server. `profile` is the server profile
    /// that was played (`original`, `160`…).
    case reportPlay(playID: UUID, ref: MediaRef, startedAt: Date, playedSeconds: TimeInterval, completed: Bool, profile: String, fromDownload: Bool)

    var coalesceKey: String? {
        switch self {
        case .setProgress(let ref, _, _, _): "progress:\(ref)"
        case .setFavorite(let ref, _): "favorite:\(ref)"
        case .setCollectionFavorite(let collection, let id, _): "favorite:\(collection.rawValue)/\(id)"
        case .setRating(let target, let id, _): "rating:\(target.rawValue)/\(id)"
        case .setFollowing(let id, _): "follow:\(id)"
        case .replaceEpisodeQueue: "episode-queue"
        case .replaceMusicQueue: "music-queue"
        case .setEpisodeState, .addToPlaylist, .createPlaylist, .renamePlaylist, .deletePlaylist, .removeFromPlaylist,
             .reorderPlaylist, .movePlaylistEntry, .createBookmark, .deleteBookmark, .reportPlay: nil
        }
    }

    /// Edits sharing a serial key are sent strictly in order, and a conflict on one holds back
    /// the rest (per item for coalescing writes, per playlist for playlist edits).
    var serialKey: String? {
        switch self {
        case .createBookmark(_, _, _, let id?), .deleteBookmark(let id): "bookmark:\(id)"
        default: coalesceKey ?? playlistID.map { "playlist:\($0)" }
        }
    }

    var isCreation: Bool {
        switch self {
        case .createPlaylist, .createBookmark: true
        default: false
        }
    }

    /// The playlist this edits, if any (serialized per playlist; conflicts block later edits).
    var playlistID: Playlist.ID? {
        switch self {
        case .addToPlaylist(let id, _), .renamePlaylist(let id, _), .deletePlaylist(let id),
             .removeFromPlaylist(let id, _), .reorderPlaylist(let id, _), .movePlaylistEntry(let id, _, _, _): id
        case .createPlaylist(let id, _, _): id
        default: nil
        }
    }

    /// The same edit addressed to a playlist's server id (after `createPlaylist` succeeded).
    func replacingPlaylistID(_ old: Playlist.ID, with new: Playlist.ID) -> OutboxMutation {
        func swap(_ id: Playlist.ID) -> Playlist.ID { id == old ? new : id }
        return switch self {
        case .addToPlaylist(let id, let track): .addToPlaylist(playlistID: swap(id), trackID: track)
        case .renamePlaylist(let id, let name): .renamePlaylist(playlistID: swap(id), name: name)
        case .deletePlaylist(let id): .deletePlaylist(playlistID: swap(id))
        case .removeFromPlaylist(let id, let entries): .removeFromPlaylist(playlistID: swap(id), entryIDs: entries)
        case .reorderPlaylist(let id, let entries): .reorderPlaylist(playlistID: swap(id), entryIDs: entries)
        case .movePlaylistEntry(let id, let entry, let before, let after): .movePlaylistEntry(playlistID: swap(id), entryID: entry, before: before, after: after)
        default: self
        }
    }
}

enum MusicCollection: String, Hashable, Sendable, Codable {
    case album, artist
}

extension MusicCollection: DatabaseValueConvertible {}

/// A favourited album or artist.
struct CollectionFavorite: Hashable, Sendable, Codable {
    var collection: MusicCollection
    var id: String

    /// `album:<id>` / `artist:<id>`, as the feed names a favourite.
    var key: String { "\(collection.rawValue):\(id)" }
}

struct CollectionFavoriteRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "collectionFavorite"
    var collection: MusicCollection
    var itemID: String
    var createdAt: Date

    var favorite: CollectionFavorite { CollectionFavorite(collection: collection, id: itemID) }
}

/// A saved place in a book or episode (book positions are book-wide).
struct BookmarkRecord: Codable, FetchableRecord, PersistableRecord, Hashable, Sendable, Identifiable {
    static let databaseTableName = "bookmark"
    /// The server's id, or `local-…` until the create's receipt arrives.
    var id: String
    var kind: MediaKind
    var itemID: String
    /// On the item's timeline (book-wide for audiobooks).
    var position: TimeInterval
    var note: String
    var createdAt: Date

    var ref: MediaRef { MediaRef(kind, itemID) }
    var isSynced: Bool { !id.hasPrefix("local-") }
}

enum RatingTarget: String, Hashable, Sendable, Codable {
    case album, track, book, episode
}

enum OutboxState: String, Codable, Hashable, Sendable, DatabaseValueConvertible {
    /// Waiting to be sent (or re-sent after a transport failure).
    case pending
    /// The server rejected it with a stale revision; the listener must choose.
    case conflicted
    /// The server rejected it permanently; kept for diagnostics, never retried.
    case failed
}

/// Persisted before sending. An upgrade must never move a retry to a different
/// endpoint or translate an old bookmark against a newly replaced audio file.
/// The playlist request is already fully specified by the frozen mutation.
struct CreationRequest: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "creationRequest"
    let id: UUID
    let durable: Bool
    let firstAttempt: Date
    // Store the generated oneOf payload as JSON bytes. Its custom decoder
    // swallows GRDB’s signal to retry nested records with JSONDecoder.
    let bookmark: Data?
}

struct OutboxEntry: Codable, FetchableRecord, PersistableRecord, Hashable, Sendable, Identifiable {
    static let databaseTableName = "outbox"
    /// Idempotency key. Never reused for a different payload once it may have been sent.
    var id: UUID
    var sequence: Int
    var mutation: OutboxMutation
    var coalesceKey: String?
    var state: OutboxState
    var attempts: Int
    var lastError: String?
    var createdAt: Date
    var conflictPosition: TimeInterval?
    var conflictIsFinished: Bool?
    var conflictRevision: Revision?
}

extension OutboxEntry {
    /// Adds a mutation inside the caller's transaction.
    ///
    /// An unsent (never attempted) entry with the same coalesce key is replaced in place —
    /// keeping its idempotency key and, for progress, its original base revision. An entry
    /// that may already have reached the server is left alone and a new one is appended, so a
    /// key is never reused with a different payload.
    @discardableResult
    static func enqueue(_ mutation: OutboxMutation, in db: Database, now: Date = Date()) throws -> OutboxEntry {
        // While the listener hasn't resolved a conflict for this item, newer local positions
        // update the conflict's "this device" side instead of queueing doomed writes.
        if case .setProgress = mutation, let key = mutation.coalesceKey,
           var conflicted = try OutboxEntry
            .filter(Column("coalesceKey") == key && Column("state") == OutboxState.conflicted.rawValue)
            .fetchOne(db) {
            conflicted.mutation = mutation.preservingBaseRevision(of: conflicted.mutation)
            try conflicted.update(db)
            return conflicted
        }
        if let key = mutation.coalesceKey,
           var existing = try OutboxEntry
            .filter(Column("coalesceKey") == key && Column("state") == OutboxState.pending.rawValue && Column("attempts") == 0)
            .order(Column("sequence").desc)
            .fetchOne(db) {
            existing.mutation = mutation.preservingBaseRevision(of: existing.mutation)
            try existing.update(db)
            return existing
        }
        let sequence = (try Int.fetchOne(db, sql: "SELECT MAX(sequence) FROM outbox") ?? 0) + 1
        let entry = OutboxEntry(
            id: UUID(), sequence: sequence, mutation: mutation, coalesceKey: mutation.coalesceKey,
            state: .pending, attempts: 0, lastError: nil, createdAt: now,
            conflictPosition: nil, conflictIsFinished: nil, conflictRevision: nil
        )
        try entry.insert(db)
        return entry
    }
}

extension OutboxMutation {
    func preservingBaseRevision(of older: OutboxMutation) -> OutboxMutation {
        guard case .setProgress(let ref, let position, let isFinished, _) = self,
              case .setProgress(_, _, _, let base) = older else { return self }
        return .setProgress(ref: ref, position: position, isFinished: isFinished, baseRevision: base)
    }

    func rebased(to revision: Revision?) -> OutboxMutation {
        guard case .setProgress(let ref, let position, let isFinished, _) = self else { return self }
        return .setProgress(ref: ref, position: position, isFinished: isFinished, baseRevision: revision)
    }
}
