import Foundation

// The seam the generated NeptoneD client implements. Nothing above this file knows about HTTP;
// status codes are mapped to `RemoteAPIError` by the implementation.

/// One page of the server's change feed.
struct ChangePage: Hashable, Sendable {
    var upserts: [CatalogEntity]
    var deletions: [EntityKey]
    /// Opaque; pass back unchanged to continue from here.
    var nextCursor: String
    var hasMore: Bool
    /// The server's clock for this response (HTTP `Date` or a body timestamp). Required for
    /// the exchange to count as server contact for the 30-day offline rule: without it the
    /// device can't prove the server was reached at a particular time, so it fails closed.
    var serverTime: Date? = nil
}

enum CatalogEntity: Hashable, Sendable {
    case artist(Artist)
    case album(Album)
    case track(Track)
    case playlist(Playlist)
    case show(Show)
    case episode(Episode)
    case book(Book)
    /// The server's saved position for this account.
    case progress(PlaybackProgress)
}

struct EntityKey: Hashable, Sendable {
    enum EntityType: String, Hashable, Sendable {
        case artist, album, track, playlist, show, episode, book
    }

    var type: EntityType
    var id: String

    /// The playable item a deletion removes, if any (used to erase its download).
    var mediaRef: MediaRef? {
        switch type {
        case .track: MediaRef(.music, id)
        case .episode: MediaRef(.podcasts, id)
        case .book: MediaRef(.audiobooks, id)
        case .artist, .album, .playlist, .show: nil
        }
    }
}

/// The server's current record, returned with a 412.
struct ServerProgress: Hashable, Sendable {
    var position: TimeInterval
    var isFinished: Bool
    var revision: Int
}

struct MutationReceipt: Hashable, Sendable {
    /// New revision of the written record (progress, playlist), if it has one.
    var newRevision: Int?
    /// The server's clock for this response; see `ChangePage.serverTime`.
    var serverTime: Date? = nil
}

enum RemoteAPIError: Error, Hashable, Sendable {
    /// HTTP 410 (or equivalent): the cursor is older than the server's retained history.
    case cursorExpired
    /// HTTP 412: the write was based on a stale revision. Never retried automatically.
    case preconditionFailed(ServerProgress)
    /// HTTP 401 after refresh failed: credentials must be renewed.
    case unauthorized
    /// The server revoked this device.
    case deviceRevoked
    /// The item no longer exists or is no longer granted (HTTP 404).
    case notFound
    /// A permanent rejection (other 4xx). Retrying the same payload cannot succeed.
    case rejected(status: Int, code: String)
    /// Network or 5xx failure; safe to retry later with the same idempotency key.
    case transient(String)
}

protocol RemoteAPI: Sendable {
    /// Upserts and deletions since `cursor` (nil = from the beginning), at most `limit` entities.
    func fetchChanges(since cursor: String?, limit: Int) async throws -> ChangePage
    /// Sends one mutation. The server deduplicates on `idempotencyKey` and rejects a reused key
    /// carrying a different payload.
    func send(_ mutation: OutboxMutation, idempotencyKey: UUID) async throws -> MutationReceipt
}
