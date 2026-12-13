import Foundation
import GRDB

// Catalog domain models are stored as-is; nested values (artwork, chapters, file segments)
// become JSON columns.

extension MediaKind: DatabaseValueConvertible {}
extension AudioProfile: DatabaseValueConvertible {}
extension DownloadState: DatabaseValueConvertible {}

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
    var serverRevision: Int?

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
    }

    var record: DownloadRecord {
        DownloadRecord(ref: MediaRef(kind, itemID), title: title, profile: profile, state: state,
                       audioVersion: audioVersion, expectedDigest: expectedDigest, totalBytes: totalBytes,
                       receivedBytes: receivedBytes, contentType: contentType, fileName: fileName,
                       attempts: attempts, failureReason: failureReason, createdAt: createdAt, updatedAt: updatedAt)
    }
}

// MARK: Outbox

/// A change made on this device that the server hasn't acknowledged yet.
enum OutboxMutation: Hashable, Sendable, Codable {
    /// Conditional on `baseRevision` (nil means "create": `If-None-Match: *`).
    case setProgress(ref: MediaRef, position: TimeInterval, isFinished: Bool, baseRevision: Int?)
    case addToPlaylist(playlistID: Playlist.ID, trackID: Track.ID)
    case setFavorite(ref: MediaRef, isFavorite: Bool)

    var coalesceKey: String? {
        switch self {
        case .setProgress(let ref, _, _, _): "progress:\(ref)"
        case .setFavorite(let ref, _): "favorite:\(ref)"
        case .addToPlaylist: nil
        }
    }
}

enum OutboxState: String, Codable, Hashable, Sendable, DatabaseValueConvertible {
    /// Waiting to be sent (or re-sent after a transport failure).
    case pending
    /// The server rejected it with a stale revision; the listener must choose.
    case conflicted
    /// The server rejected it permanently; kept for diagnostics, never retried.
    case failed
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
    var conflictRevision: Int?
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

    func rebased(to revision: Int?) -> OutboxMutation {
        guard case .setProgress(let ref, let position, let isFinished, _) = self else { return self }
        return .setProgress(ref: ref, position: position, isFinished: isFinished, baseRevision: revision)
    }
}
