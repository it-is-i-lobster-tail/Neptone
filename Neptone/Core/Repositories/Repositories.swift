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
    func changes() -> AsyncStream<Void>
}

protocol PodcastRepository: Sendable {
    func shows() async throws -> [Show]
    func episodes() async throws -> [Episode]
    /// Shows ordered by most recent listening, newest first.
    func recentShowIDs() async throws -> [Show.ID]
    func noteListened(toShow showID: Show.ID) async throws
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
    func favorites() async throws -> Set<MediaRef>
    func setFavorite(_ ref: MediaRef, _ isFavorite: Bool) async throws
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
    var serverRevision: Int
    var outboxID: UUID

    var id: MediaRef { ref }
}

protocol AccountRepository: Sendable {
    func state() async -> AccountState
    func stateUpdates() -> AsyncStream<AccountState>
    func signIn(_ result: EnrollmentResult) async throws
    func signOut() async throws
    /// Called when the server reports this device revoked.
    func markRevoked() async
    /// Called when the certificate expired (locally or `403 device_expired`).
    func markExpired() async
}

extension AccountRepository {
    func markExpired() async {}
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
}
