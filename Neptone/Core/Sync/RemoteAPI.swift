import Foundation

// The seam the sync engine talks to. `LiveRemoteAPI` implements it over the generated NeptoneD
// client; nothing above this file knows about HTTP. Status codes and Problem codes are mapped
// to `RemoteAPIError` by the implementation.

/// One page of the server's change feed.
struct ChangePage: Hashable, Sendable {
    var upserts: [CatalogEntity]
    var deletions: [EntityKey]
    /// Opaque; pass back unchanged to continue from here.
    var nextCursor: String
    var hasMore: Bool
    /// The server answered a cursor with a complete snapshot (grants changed): local rows it
    /// doesn't list must go, so the engine restarts as a full resync.
    var isFullSnapshot = false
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
    /// A favourited playable item.
    case favorite(MediaRef)
    /// A favourited album or artist.
    case collectionFavorite(CollectionFavorite)
    /// A bookmark in a book or episode (feed `book_bookmark` / `episode_bookmark`).
    case bookmark(BookmarkRecord)
    /// The episode queue's revision (feed `episode_queue`), for the next conditional write.
    case episodeQueue(revision: Revision, episodeIDs: [Episode.ID])
}

struct EntityKey: Hashable, Sendable {
    enum EntityType: String, Hashable, Sendable {
        case artist, album, track, playlist, show, episode, book
        /// `id` is the favourited item's `MediaRef.description` (`music/<id>`…).
        case favorite
        /// `id` is `CollectionFavorite.key` (`album:<id>`).
        case collectionFavorite
        case bookmark
        /// `id` is the item's `MediaRef.description`.
        case progress
    }

    var type: EntityType
    var id: String

    /// The playable item a deletion removes, if any (used to erase its download).
    var mediaRef: MediaRef? {
        switch type {
        case .track: MediaRef(.music, id)
        case .episode: MediaRef(.podcasts, id)
        case .book: MediaRef(.audiobooks, id)
        case .artist, .album, .playlist, .show, .favorite, .collectionFavorite, .bookmark, .progress: nil
        }
    }
}

/// The server's current record, fetched after a 412.
struct ServerProgress: Hashable, Sendable {
    var position: TimeInterval
    var isFinished: Bool
    var revision: Revision
}

/// What the change feed doesn't carry (NeptoneD's `/v1/sync` currently emits music catalog
/// changes only): positions, and complete current lists for playlists, favourites,
/// audiobooks and podcasts. A nil list means "not provided" (kind not configured on the
/// server, or the feed already covers it); a provided list replaces the local table.
struct AccountSnapshot: Hashable, Sendable {
    var progress: [PlaybackProgress] = []
    var playlists: [Playlist]?
    /// Single playlists fetched again (after "use the server's version" when the feed carries
    /// playlists); nil entries are gone from the server.
    var refetchedPlaylists: [Playlist.ID: Playlist?] = [:]
    var favorites: Set<MediaRef>?
    var collectionFavorites: Set<CollectionFavorite>?
    /// Every bookmark, from `GET /me/bookmarks`, when the feed doesn't carry them.
    var bookmarks: [BookmarkRecord]?
    var books: [Book]?
    var shows: [Show]?
    var episodes: [Episode]?
}

struct MutationReceipt: Hashable, Sendable {
    /// New revision of the written record (progress, playlist, queue), if it has one.
    var newRevision: Revision?
    /// The server id assigned by a create (`createPlaylist`).
    var createdID: String?
    /// The playlist as the server now has it, after a playlist write.
    var playlist: Playlist?
}

enum RemoteAPIError: Error, Hashable, Sendable {
    /// `410 cursor_expired`: the cursor is older than the server's retained history.
    case cursorExpired
    /// `412` on a position write: the write was based on a stale revision. Never retried
    /// automatically; the listener chooses.
    case preconditionFailed(ServerProgress)
    /// `412` on a playlist or queue write. `current` is the server's revision now, if known.
    case staleRevision(current: Revision?)
    /// `401 device_required`, or no credential on this device.
    case unauthorized
    /// `403 device_denied`: the server revoked this device.
    case deviceRevoked
    /// `403 account_disabled`.
    case accountDisabled
    /// The certificate expired (`403 device_expired`, or the TLS `certificate_expired` alert):
    /// the device must enroll again.
    case reenrollRequired
    /// The item no longer exists or is no longer granted (`404`).
    case notFound
    /// A permanent rejection (other 4xx, including `422 idempotency_key_reused` and
    /// `428 precondition_required`). Retrying the same payload cannot succeed.
    case rejected(status: Int, code: String)
    /// Network failure, 5xx, `429`, `409 idempotency_in_progress`: safe to retry later with
    /// the same idempotency key.
    case transient(String)

    /// The device can no longer talk to the server until the listener acts.
    var stopsAllTraffic: Bool {
        switch self {
        case .deviceRevoked, .accountDisabled, .reenrollRequired, .unauthorized: true
        default: false
        }
    }
}

protocol RemoteAPI: Sendable {
    /// Upserts and deletions since `cursor` (nil = full snapshot), at most `limit` entities.
    func fetchChanges(since cursor: String?, limit: Int) async throws -> ChangePage
    /// Sends one mutation. The server deduplicates on `idempotencyKey` and rejects a reused key
    /// carrying a different payload.
    func send(_ mutation: OutboxMutation, idempotencyKey: UUID) async throws -> MutationReceipt
    func prepareBookmark(_ mutation: OutboxMutation) async throws -> Data?
    func sendCreation(_ mutation: OutboxMutation, request: CreationRequest) async throws -> MutationReceipt
    /// Positions and the lists the change feed doesn't carry; see `AccountSnapshot`.
    func fetchAccountState() async throws -> AccountSnapshot
}

extension RemoteAPI {
    func prepareBookmark(_ mutation: OutboxMutation) async throws -> Data? { nil }
    func sendCreation(_ mutation: OutboxMutation, request: CreationRequest) async throws -> MutationReceipt {
        guard !request.durable else { throw RemoteAPIError.rejected(status: 405, code: "durable_creation_unsupported") }
        return try await send(mutation, idempotencyKey: request.id)
    }
    func fetchAccountState() async throws -> AccountSnapshot { AccountSnapshot() }
}
