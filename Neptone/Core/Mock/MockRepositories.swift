#if DEBUG
// Demo-catalog repositories for previews, tests and `-useMockData`. Not compiled into release
// builds, so a shipped app can never show fake data.

import Foundation

// In-memory repositories over `MockCatalog`. State lives for the life of the process, which
// matches the demo app's behaviour before the store existed.

actor MockMusicRepository: MusicRepository {
    private var storedPlaylists: [Playlist]
    private let isEmpty: Bool
    private let broadcaster = Broadcaster<Void>()

    init(empty: Bool = false) {
        isEmpty = empty
        storedPlaylists = empty ? [] : MockCatalog.playlists
    }

    func artists() -> [Artist] { isEmpty ? [] : MockCatalog.artists }
    func albums() -> [Album] { isEmpty ? [] : MockCatalog.albums }
    func tracks() -> [Track] { isEmpty ? [] : MockCatalog.tracks }
    func playlists() -> [Playlist] { storedPlaylists }

    func addTrack(_ trackID: Track.ID, toPlaylist playlistID: Playlist.ID) throws {
        guard let index = storedPlaylists.firstIndex(where: { $0.id == playlistID }),
              !storedPlaylists[index].trackIDs.contains(trackID) else { return }
        storedPlaylists[index].trackIDs.append(trackID)
        broadcaster.send()
    }

    func createPlaylist(named name: String, trackIDs: [Track.ID]) -> Playlist.ID {
        let id = "local-\(UUID().uuidString)"
        storedPlaylists.append(Playlist(id: id, title: name, trackIDs: trackIDs))
        broadcaster.send()
        return id
    }

    func renamePlaylist(_ id: Playlist.ID, to name: String) {
        edit(id) { $0.title = name }
    }

    func setRating(_ trackID: Track.ID, stars: Int?) {}

    func deletePlaylist(_ id: Playlist.ID) {
        storedPlaylists.removeAll { $0.id == id }
        broadcaster.send()
    }

    func addTracks(_ trackIDs: [Track.ID], toPlaylist id: Playlist.ID) {
        edit(id) { playlist in
            for track in trackIDs where !playlist.trackIDs.contains(track) { playlist.trackIDs.append(track) }
        }
    }

    func removeEntries(at offsets: IndexSet, fromPlaylist id: Playlist.ID) {
        edit(id) { $0.trackIDs.remove(atOffsets: offsets) }
    }

    func moveEntry(at source: Int, to destination: Int, inPlaylist id: Playlist.ID) {
        edit(id) { $0.trackIDs.move(fromOffsets: IndexSet(integer: source), toOffset: destination) }
    }

    private func edit(_ id: Playlist.ID, _ change: (inout Playlist) -> Void) {
        guard let index = storedPlaylists.firstIndex(where: { $0.id == id }) else { return }
        change(&storedPlaylists[index])
        broadcaster.send()
    }

    nonisolated func changes() -> AsyncStream<Void> { broadcaster.stream() }
}

actor MockPodcastRepository: PodcastRepository {
    private var recent: [Show.ID]
    private let isEmpty: Bool
    private let broadcaster = Broadcaster<Void>()

    init(empty: Bool = false) {
        isEmpty = empty
        recent = empty ? [] : MockCatalog.recentShowIDs
    }

    func shows() -> [Show] { isEmpty ? [] : MockCatalog.shows }
    func setPlayed(_ episodeID: Episode.ID, _ played: Bool) {}
    func setFollowing(_ showID: Show.ID, _ following: Bool) {}
    func episodes() -> [Episode] { isEmpty ? [] : MockCatalog.episodes }
    func recentShowIDs() -> [Show.ID] { recent }

    func noteListened(toShow showID: Show.ID) {
        guard recent.first != showID else { return }
        recent.removeAll { $0 == showID }
        recent.insert(showID, at: 0)
        broadcaster.send()
    }

    nonisolated func changes() -> AsyncStream<Void> { broadcaster.stream() }
}

actor MockAudiobookRepository: AudiobookRepository {
    private var recent: [Book.ID]
    private let isEmpty: Bool
    private let broadcaster = Broadcaster<Void>()

    init(empty: Bool = false) {
        isEmpty = empty
        recent = empty ? [] : MockCatalog.recentBookIDs
    }

    func books() -> [Book] { isEmpty ? [] : MockCatalog.books }
    func recentBookIDs() -> [Book.ID] { recent }

    func noteListened(toBook bookID: Book.ID) {
        guard !isEmpty, recent.first != bookID, MockCatalog.books.contains(where: { $0.id == bookID }) else { return }
        recent.removeAll { $0 == bookID }
        recent.insert(bookID, at: 0)
        broadcaster.send()
    }

    nonisolated func changes() -> AsyncStream<Void> { broadcaster.stream() }
}

actor MockListeningStateRepository: ListeningStateRepository {
    private var progress: [MediaRef: PlaybackProgress]
    private var storedQueue: [MediaRef] = []
    private var storedFavorites: Set<MediaRef> = []
    private var conflicts: [ProgressConflict] = []
    private let broadcaster = Broadcaster<Void>()

    init(empty: Bool = false) {
        let saved = empty ? [:] : MockCatalog.savedPositions
        progress = saved.reduce(into: [:]) { result, entry in
            result[entry.key] = PlaybackProgress(
                ref: entry.key, position: entry.value, isFinished: false,
                updatedAt: Date(timeIntervalSince1970: 0), serverRevision: "00000000000000000000000000000001"
            )
        }
    }

    func allProgress() -> [MediaRef: PlaybackProgress] { progress }

    func saveProgress(_ ref: MediaRef, position: TimeInterval, isFinished: Bool, sync: Bool) {
        let previous = progress[ref]
        progress[ref] = PlaybackProgress(
            ref: ref, position: position, isFinished: isFinished,
            updatedAt: Date(), serverRevision: previous?.serverRevision
        )
        broadcaster.send()
    }

    func queue() -> [MediaRef] { storedQueue }
    func saveQueue(_ refs: [MediaRef]) { storedQueue = refs }
    private var storedUpNext: [Episode.ID] = []
    private let upNextBroadcaster = Broadcaster<Void>()
    func upNext() -> [Episode.ID] { storedUpNext }
    func saveUpNext(_ episodeIDs: [Episode.ID]) {
        guard storedUpNext != episodeIDs else { return }
        storedUpNext = episodeIDs
        upNextBroadcaster.send()
    }
    func saveMusicQueue(_ trackIDs: [Track.ID], currentIndex: Int, position: TimeInterval) {}
    nonisolated func upNextChanges() -> AsyncStream<Void> { upNextBroadcaster.stream() }
    func favorites() -> Set<MediaRef> { storedFavorites }

    func setFavorite(_ ref: MediaRef, _ isFavorite: Bool) {
        if isFavorite { storedFavorites.insert(ref) } else { storedFavorites.remove(ref) }
        broadcaster.send()
    }

    private var storedCollectionFavorites: Set<CollectionFavorite> = []

    func collectionFavorites() -> Set<CollectionFavorite> { storedCollectionFavorites }

    func setFavorite(_ favorite: CollectionFavorite, _ isFavorite: Bool) {
        if isFavorite { storedCollectionFavorites.insert(favorite) } else { storedCollectionFavorites.remove(favorite) }
        broadcaster.send()
    }

    private var storedBookmarks: [BookmarkRecord] = []
    func bookmarks() -> [BookmarkRecord] { storedBookmarks.sorted { $0.createdAt > $1.createdAt } }
    func addBookmark(_ ref: MediaRef, at position: TimeInterval, note: String) {
        storedBookmarks.append(BookmarkRecord(id: "local-\(UUID().uuidString)", kind: ref.kind, itemID: ref.id, position: position, note: note, createdAt: Date()))
        broadcaster.send()
    }
    func deleteBookmark(_ id: BookmarkRecord.ID) {
        storedBookmarks.removeAll { $0.id == id }
        broadcaster.send()
    }

    func progressConflicts() -> [ProgressConflict] { conflicts }

    func resolveConflict(_ conflict: ProgressConflict, keeping choice: ProgressConflict.Choice) {
        conflicts.removeAll { $0.ref == conflict.ref }
        if choice == .server {
            saveProgress(conflict.ref, position: conflict.serverPosition, isFinished: conflict.serverIsFinished, sync: false)
        }
        broadcaster.send()
    }

    nonisolated func changes() -> AsyncStream<Void> { broadcaster.stream() }
}

actor MockAccountRepository: AccountRepository {
    private var current: AccountState
    private let broadcaster = Broadcaster<AccountState>()

    init(state: AccountState = .signedOut) {
        current = state
    }

    func state() -> AccountState { current }
    nonisolated func stateUpdates() -> AsyncStream<AccountState> { broadcaster.stream() }

    func signIn(_ result: EnrollmentResult) {
        current = .signedIn(result.account)
        broadcaster.send(current)
    }

    func signOut() {
        current = .signedOut
        broadcaster.send(current)
    }

    func markRevoked() {
        current = .revoked(serverName: current.account?.serverName ?? "NeptoneD")
        broadcaster.send(current)
    }

    func markDisabled() {
        guard let account = current.account else { return }
        current = .disabled(account)
        broadcaster.send(current)
    }

    func markNeedsReenrollment() {
        guard let account = current.account else { return }
        current = .needsReenrollment(account)
        broadcaster.send(current)
    }

    func update(from me: ServerAccount) {
        current = .signedIn(me)
        broadcaster.send(current)
    }
}

actor MockDownloadsRepository: DownloadsRepository {
    private var records: [MediaRef: DownloadRecord] = [:]
    private var storedSettings = DownloadSettings()
    private let broadcaster = Broadcaster<Void>()

    func downloads() -> [DownloadRecord] { records.values.sorted { $0.createdAt < $1.createdAt } }
    nonisolated func updates() -> AsyncStream<Void> { broadcaster.stream() }

    func enqueue(_ request: DownloadRequest) {
        records[request.ref] = DownloadRecord(
            ref: request.ref, title: request.title,
            profile: storedSettings.profile(for: request.ref.kind, onCellular: false),
            state: .completed, audioVersion: request.audioVersion, expectedDigest: request.expectedDigest,
            totalBytes: 1, receivedBytes: 1, contentType: nil, fileName: UUID().uuidString,
            attempts: 1, failureReason: nil, createdAt: Date(), updatedAt: Date(),
            group: request.group, partCount: request.parts.count
        )
        broadcaster.send()
    }

    func enqueue(_ requests: [DownloadRequest]) {
        requests.forEach { enqueue($0) }
    }

    func removeAll() {
        records.removeAll()
        broadcaster.send()
    }

    func pause(_ ref: MediaRef) {}
    func resume(_ ref: MediaRef) {}

    func cancel(_ ref: MediaRef) {
        records[ref] = nil
        broadcaster.send()
    }

    func settings() -> DownloadSettings { storedSettings }

    func updateSettings(_ settings: DownloadSettings) {
        storedSettings = settings
        broadcaster.send()
    }

    func offlineAvailability() -> OfflineAvailability { .available(daysRemaining: 30) }
}
#endif
