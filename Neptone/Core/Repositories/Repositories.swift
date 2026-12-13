import Foundation

// The UI reads and writes through these protocols only. Music, podcasts and audiobooks are
// separate backends with separate protocols; nothing here lets one kind masquerade as another.
//
// Every protocol is `Sendable` and async. Change feeds are `AsyncStream<Void>` pings: a
// subscriber re-reads what it needs when one arrives. Implementations:
//   * `Mock*Repository` (previews, unit tests, `-useMockData`)
//   * `Store*Repository` (the on-device GRDB store, filled by `SyncEngine`)

protocol MusicRepository: Sendable {
    func artists() async throws -> [Artist]
    func albums() async throws -> [Album]
    func tracks() async throws -> [Track]
    func playlists() async throws -> [Playlist]
    func addTrack(_ trackID: Track.ID, toPlaylist playlistID: Playlist.ID) async throws
    /// Playlist edits: applied locally at once, then queued for the server. Positions are
    /// indices into `Playlist.trackIDs`. Throws `PlaylistEditError.notYetSynced` for rows the
    /// server doesn't know yet.
    func createPlaylist(named name: String, trackIDs: [Track.ID]) async throws -> Playlist.ID
    func renamePlaylist(_ id: Playlist.ID, to name: String) async throws
    func deletePlaylist(_ id: Playlist.ID) async throws
    func addTracks(_ trackIDs: [Track.ID], toPlaylist id: Playlist.ID) async throws
    func removeEntries(at offsets: IndexSet, fromPlaylist id: Playlist.ID) async throws
    func moveEntry(at source: Int, to destination: Int, inPlaylist id: Playlist.ID) async throws
    /// Rates a track 1–5 stars, or clears its rating (nil).
    func setRating(_ trackID: Track.ID, stars: Int?) async throws
    func changes() -> AsyncStream<Void>
}

protocol PodcastRepository: Sendable {
    func shows() async throws -> [Show]
    func episodes() async throws -> [Episode]
    /// Shows ordered by most recent listening, newest first.
    func recentShowIDs() async throws -> [Show.ID]
    func noteListened(toShow showID: Show.ID) async throws
    /// Mark as played (read and completed) or unplayed (`PATCH /me/episodes/{id}`).
    func setPlayed(_ episodeID: Episode.ID, _ played: Bool) async throws
    /// Follow or unfollow a show (`PUT`/`DELETE /me/follows/{id}`).
    func setFollowing(_ showID: Show.ID, _ following: Bool) async throws
    func changes() -> AsyncStream<Void>
}

protocol AudiobookRepository: Sendable {
    func books() async throws -> [Book]
    /// Books ordered by most recent listening, newest first.
    func recentBookIDs() async throws -> [Book.ID]
    func noteListened(toBook bookID: Book.ID) async throws
    func changes() -> AsyncStream<Void>
}

/// Positions, queue and favourites. Shared by the three kinds because the player owns them,
/// but every record is keyed by a `MediaRef` that names its backend.
protocol ListeningStateRepository: Sendable {
    func allProgress() async throws -> [MediaRef: PlaybackProgress]
    /// Saves locally. When `sync` is true the change is also queued for the server.
    func saveProgress(_ ref: MediaRef, position: TimeInterval, isFinished: Bool, sync: Bool) async throws
    func queue() async throws -> [MediaRef]
    func saveQueue(_ refs: [MediaRef]) async throws
    /// Podcast Up Next, synced with the server's episode queue (`PUT /me/queue`, feed
    /// `episode_queue`).
    func upNext() async throws -> [Episode.ID]
    /// Saves Up Next and, when it changed, queues it for the server.
    func saveUpNext(_ episodeIDs: [Episode.ID]) async throws
    /// Queues the music queue for `PUT /me/music-queue` when its tracks changed.
    func saveMusicQueue(_ trackIDs: [Track.ID], currentIndex: Int, position: TimeInterval) async throws
    /// Pings when Up Next may have changed (another device's change arrived).
    func upNextChanges() -> AsyncStream<Void>
    func favorites() async throws -> Set<MediaRef>
    func setFavorite(_ ref: MediaRef, _ isFavorite: Bool) async throws
    /// Favourite albums and artists (kept locally and synced like item favourites).
    func collectionFavorites() async throws -> Set<CollectionFavorite>
    func setFavorite(_ favorite: CollectionFavorite, _ isFavorite: Bool) async throws
    /// Audiobook and episode bookmarks (from the feed, plus ones made here), newest first.
    func bookmarks() async throws -> [BookmarkRecord]
    /// A bookmark at a position on the item's timeline; `note` may be empty.
    func addBookmark(_ ref: MediaRef, at position: TimeInterval, note: String) async throws
    func deleteBookmark(_ id: BookmarkRecord.ID) async throws
    /// Server conflicts awaiting the listener's choice.
    func progressConflicts() async throws -> [ProgressConflict]
    func resolveConflict(_ conflict: ProgressConflict, keeping choice: ProgressConflict.Choice) async throws
    func changes() -> AsyncStream<Void>
}

/// Two devices moved the same position. Both are shown; nothing is chosen automatically.
struct ProgressConflict: Hashable, Sendable, Identifiable {
    enum Choice: Sendable { case local, server }

    var ref: MediaRef
    var localPosition: TimeInterval
    var localIsFinished: Bool
    var serverPosition: TimeInterval
    var serverIsFinished: Bool
    var serverRevision: Revision
    var outboxID: UUID
    /// When this device saved its position.
    var localUpdatedAt: Date?

    var id: MediaRef { ref }
}

protocol AccountRepository: Sendable {
    func state() async -> AccountState
    func stateUpdates() -> AsyncStream<AccountState>
    func signIn(_ result: EnrollmentResult) async throws
    func signOut() async throws
    /// Called when the server reports this device revoked.
    func markRevoked() async
    /// `403 account_disabled`. Nothing is erased.
    func markDisabled() async
    /// The certificate expired or the server no longer accepts it: sign in again.
    func markNeedsReenrollment() async
    /// A successful `GET /v1/me`: refreshed grants, features and certificate dates. Clears a
    /// disabled state (the operator re-enabled the account).
    func update(from me: ServerAccount) async
}

protocol DownloadsRepository: Sendable {
    func downloads() async -> [DownloadRecord]
    func updates() -> AsyncStream<Void>
    func enqueue(_ request: DownloadRequest) async throws
    func pause(_ ref: MediaRef) async
    func resume(_ ref: MediaRef) async
    func cancel(_ ref: MediaRef) async
    func settings() async -> DownloadSettings
    func updateSettings(_ settings: DownloadSettings) async
    func offlineAvailability() async -> OfflineAvailability
    /// Several items at once (an album or playlist).
    func enqueue(_ requests: [DownloadRequest]) async
    /// Erases every download (Settings → Storage → Remove All Downloads).
    func removeAll() async
}

extension DownloadsRepository {
    func enqueue(_ requests: [DownloadRequest]) async {
        for request in requests { try? await enqueue(request) }
    }
}
