import Foundation
import Observation

/// Observable read model over the three media repositories and the listening state.
///
/// Screens read the flattened `MediaItem` adapter from here; the per-kind domain models stay
/// available for screens that migrate to them. Every change feed triggers a reload of the
/// affected slice only.
@MainActor
@Observable
final class LibraryModel {
    private(set) var items: [MediaItem] = []
    private(set) var playlists: [MusicPlaylist] = []
    private(set) var recentChannels: [String] = []
    private(set) var recentAudiobookIDs: [Book.ID] = []
    private(set) var progress: [MediaRef: PlaybackProgress] = [:]
    /// Favourite albums and artists.
    private(set) var collectionFavorites: Set<CollectionFavorite> = []
    /// Favourite songs, books and episodes.
    private(set) var itemFavorites: Set<MediaRef> = []
    /// Audiobook and episode bookmarks.
    private(set) var bookmarks: [BookmarkRecord] = []
    /// `GET /me/inbox` (new episodes of followed shows); nil when the server can't say.
    private(set) var inboxIDs: [Episode.ID]?
    /// Podcast Up Next (the server's episode queue), in order.
    private(set) var upNextIDs: [Episode.ID] = []
    /// Called when Up Next changed in the store (another device's order arrived).
    @ObservationIgnored var onUpNextChange: (([Episode.ID]) -> Void)?
    /// `GET /v1/me/home` (cached); nil without a server.
    private(set) var home: HomeSnapshot?
    @ObservationIgnored private var homeFetchedAt: Date?
    private(set) var hasLoaded = false
    private(set) var loadError: String?

    private(set) var tracks: [Track] = [] {
        didSet { ratings = Dictionary(tracks.compactMap { track in track.rating.map { (track.id, $0) } }, uniquingKeysWith: { a, _ in a }) }
    }
    private var ratings: [Track.ID: Int] = [:]
    private(set) var episodes: [Episode] = []
    private(set) var books: [Book] = []
    private(set) var shows: [Show] = []
    private var rawPlaylists: [Playlist] = []

    @ObservationIgnored private let dependencies: AppDependencies
    @ObservationIgnored private var observers: [Task<Void, Never>] = []

    init(dependencies: AppDependencies) {
        self.dependencies = dependencies
    }

    func item(for ref: MediaRef) -> MediaItem? {
        items.first { $0.ref == ref }
    }

    /// Loads everything once, then keeps each slice fresh from its change feed.
    func start() async {
        guard observers.isEmpty else { return }
        observe(dependencies.music.changes()) { await $0.reloadMusic() }
        observe(dependencies.podcasts.changes()) { await $0.reloadPodcasts() }
        observe(dependencies.audiobooks.changes()) { await $0.reloadAudiobooks() }
        observe(dependencies.listening.changes()) { await $0.reloadProgress() }
        observe(dependencies.listening.upNextChanges()) { await $0.reloadUpNext() }
        if let catalog = dependencies.catalogService {
            home = catalog.cachedHome()
            inboxIDs = catalog.cachedInbox()
        }
        await reloadAll()
        Task { await refreshHome() }
    }

    /// Refetches home, at most once every `interval` unless forced (offline: keeps the cache).
    func refreshHome(force: Bool = false, interval: TimeInterval = 30) async {
        guard let catalog = dependencies.catalogService else { return }
        if !force, let homeFetchedAt, Date().timeIntervalSince(homeFetchedAt) < interval { return }
        homeFetchedAt = Date()
        if let snapshot = await catalog.home() { home = snapshot }
        if let inbox = await catalog.inbox() { inboxIDs = inbox }
    }

    /// Home's items of one kind that are in the library, in the server's order.
    func homeItems(_ refs: [MediaRef], kind: MediaKind) -> [MediaItem] {
        refs.filter { $0.kind == kind }.compactMap(item(for:))
    }

    func reloadAll() async {
        await reloadMusic()
        await reloadPodcasts()
        await reloadAudiobooks()
        await reloadProgress()
        await reloadUpNext()
        hasLoaded = true
    }

    // MARK: Mutations

    func add(_ item: MediaItem, toPlaylist id: Playlist.ID) {
        add([item], toPlaylist: id)
    }

    /// Adds songs (one, or an album's) that aren't in the playlist yet.
    func add(_ items: [MediaItem], toPlaylist id: Playlist.ID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        let added = items.filter { item in item.kind == .music && !playlists[index].items.contains { $0.id == item.id } }
        guard !added.isEmpty else { return }
        playlists[index].items += added
        let music = dependencies.music
        Task { await editPlaylist { try await music.addTracks(added.map(\.id), toPlaylist: id) } }
    }

    /// Why the last playlist edit couldn't be made (shown once, then cleared by the screen).
    var playlistEditError: String?

    @discardableResult
    func createPlaylist(named name: String, with items: [MediaItem] = []) async -> Playlist.ID? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let music = dependencies.music
        let tracks = items.filter { $0.kind == .music }.map(\.id)
        do {
            let id = try await music.createPlaylist(named: name, trackIDs: tracks)
            await reloadMusic()
            return id
        } catch {
            playlistEditError = error.localizedDescription
            return nil
        }
    }

    func renamePlaylist(_ id: Playlist.ID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = playlists.firstIndex(where: { $0.id == id }), playlists[index].title != name else { return }
        let old = playlists[index]
        playlists[index] = MusicPlaylist(id: old.id, title: name, items: old.items, revision: old.revision, positions: old.positions, lockedPositions: old.lockedPositions)
        let music = dependencies.music
        Task { await editPlaylist { try await music.renamePlaylist(id, to: name) } }
    }

    func deletePlaylist(_ id: Playlist.ID) {
        playlists.removeAll { $0.id == id }
        let music = dependencies.music
        Task { await editPlaylist { try await music.deletePlaylist(id) } }
    }

    /// Removes rows of `MusicPlaylist.items`.
    func removeFromPlaylist(_ id: Playlist.ID, rows: IndexSet) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        let rows = rows.filter { playlists[index].items.indices.contains($0) && !playlists[index].isLocked(row: $0) }
        guard !rows.isEmpty else { return }
        let positions = IndexSet(rows.map { playlists[index].positions[$0] })
        playlists[index].items.remove(atOffsets: IndexSet(rows))
        playlists[index].positions.remove(atOffsets: IndexSet(rows))
        let music = dependencies.music
        Task { await editPlaylist { try await music.removeEntries(at: positions, fromPlaylist: id) } }
    }

    /// Moves one row of `MusicPlaylist.items` (`List.onMove` semantics).
    func movePlaylistRow(_ id: Playlist.ID, from source: Int, to destination: Int) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        let playlist = playlists[index]
        guard playlist.items.indices.contains(source), destination != source, destination != source + 1,
              !playlist.isLocked(row: source) else { return }
        let from = playlist.positions[source]
        let to = destination < playlist.positions.count
            ? playlist.positions[destination]
            : (playlist.positions.last.map { $0 + 1 } ?? 0)
        playlists[index].items.move(fromOffsets: IndexSet(integer: source), toOffset: destination)
        let music = dependencies.music
        Task { await editPlaylist { try await music.moveEntry(at: from, to: to, inPlaylist: id) } }
    }

    private func editPlaylist(_ edit: () async throws -> Void) async {
        do {
            try await edit()
        } catch PlaylistEditError.notYetSynced {
            playlistEditError = "This playlist is still syncing with your server. Try again in a moment."
            await reloadMusic()
        } catch {
            playlistEditError = error.localizedDescription
            await reloadMusic()
        }
    }

    /// One item's bookmarks in timeline order.
    func bookmarks(for ref: MediaRef) -> [BookmarkRecord] {
        bookmarks.filter { $0.ref == ref }.sorted { $0.position < $1.position }
    }

    func addBookmark(_ ref: MediaRef, at position: TimeInterval, note: String) {
        let listening = dependencies.listening
        Task {
            try? await listening.addBookmark(ref, at: position, note: note)
            await reloadProgress()
        }
    }

    func deleteBookmark(_ id: BookmarkRecord.ID) {
        bookmarks.removeAll { $0.id == id }
        let listening = dependencies.listening
        Task { try? await listening.deleteBookmark(id) }
    }

    func isFavorite(_ favorite: CollectionFavorite) -> Bool {
        collectionFavorites.contains(favorite)
    }

    /// Favourites or unfavourites an album or artist, optimistically, then persists and syncs it.
    func toggleFavorite(_ favorite: CollectionFavorite) {
        let isFavorite = !collectionFavorites.contains(favorite)
        if isFavorite { collectionFavorites.insert(favorite) } else { collectionFavorites.remove(favorite) }
        let listening = dependencies.listening
        Task { try? await listening.setFavorite(favorite, isFavorite) }
    }

    func isFavorite(_ item: MediaItem) -> Bool {
        itemFavorites.contains(item.ref)
    }

    /// Favourites or unfavourites a song, book or episode, optimistically.
    func toggleFavorite(_ item: MediaItem) {
        let isFavorite = !itemFavorites.contains(item.ref)
        if isFavorite { itemFavorites.insert(item.ref) } else { itemFavorites.remove(item.ref) }
        let listening = dependencies.listening
        let ref = item.ref
        Task { try? await listening.setFavorite(ref, isFavorite) }
    }

    /// A song's star rating (1–5), nil when unrated.
    func rating(for item: MediaItem) -> Int? {
        guard item.kind == .music else { return nil }
        return ratings[item.id]
    }

    /// Rates a song (nil clears), optimistically.
    func setRating(_ item: MediaItem, stars: Int?) {
        guard item.kind == .music, ratings[item.id] != stars else { return }
        ratings[item.id] = stars
        let music = dependencies.music
        let id = item.id
        Task { try? await music.setRating(id, stars: stars) }
    }

    /// Records listening for the recents lists, optimistically, then persists it.
    func noteListened(to item: MediaItem) {
        switch item.kind {
        case .music:
            break
        case .podcasts:
            guard !item.ref.isPublicPodcast, !item.creator.isEmpty, recentChannels.first != item.creator else { return }
            recentChannels.removeAll { $0 == item.creator }
            recentChannels.insert(item.creator, at: 0)
            if let showID = episodes.first(where: { $0.id == item.id })?.showID {
                let podcasts = dependencies.podcasts
                Task { try? await podcasts.noteListened(toShow: showID) }
            }
        case .audiobooks:
            guard recentAudiobookIDs.first != item.id, books.contains(where: { $0.id == item.id }) else { return }
            recentAudiobookIDs.removeAll { $0 == item.id }
            recentAudiobookIDs.insert(item.id, at: 0)
            let audiobooks = dependencies.audiobooks
            Task { try? await audiobooks.noteListened(toBook: item.id) }
        }
    }

    /// Applies a saved position locally so lists update without waiting for the store.
    func applyLocalProgress(_ ref: MediaRef, position: TimeInterval, isFinished: Bool) {
        var record = progress[ref] ?? PlaybackProgress(ref: ref, position: 0, isFinished: false, updatedAt: Date(), serverRevision: nil)
        record.position = position
        record.isFinished = isFinished
        record.updatedAt = Date()
        progress[ref] = record
    }

    // MARK: Loading

    private func reloadMusic() async {
        do {
            let music = dependencies.music
            tracks = try await music.tracks()
            rawPlaylists = try await music.playlists()
            rebuildItems()
            if hasLoaded { Task { await refreshHome() } }
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func reloadPodcasts() async {
        do {
            let podcasts = dependencies.podcasts
            shows = try await podcasts.shows()
            episodes = try await podcasts.episodes()
            let titles = Dictionary(shows.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            recentChannels = try await podcasts.recentShowIDs().compactMap { titles[$0] }
            rebuildItems()
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func reloadAudiobooks() async {
        do {
            let audiobooks = dependencies.audiobooks
            books = try await audiobooks.books()
            recentAudiobookIDs = try await audiobooks.recentBookIDs()
            rebuildItems()
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func reloadUpNext() async {
        guard let ids = try? await dependencies.listening.upNext(), ids != upNextIDs else { return }
        upNextIDs = ids
        onUpNextChange?(ids)
    }

    /// New Episodes: the server's inbox (followed shows) when known and something is followed,
    /// else every unplayed episode. Episodes marked played here leave it at once.
    var newEpisodes: [MediaItem] {
        let episodes = items.filter { $0.kind == .podcasts && $0.isNew }
        guard let inboxIDs, shows.contains(where: \.isFollowed) else { return episodes.sorted { $0.releaseOrder > $1.releaseOrder } }
        let byID = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return inboxIDs.compactMap { byID[$0] }
    }

    func setPlayed(_ item: MediaItem, _ played: Bool) {
        guard item.kind == .podcasts else { return }
        if let index = items.firstIndex(where: { $0.id == item.id && $0.kind == .podcasts }) { items[index].isNew = !played }
        let podcasts = dependencies.podcasts
        Task { try? await podcasts.setPlayed(item.id, played) }
    }

    func setFollowing(_ showID: Show.ID, _ following: Bool) {
        if let index = shows.firstIndex(where: { $0.id == showID }) { shows[index].isFollowed = following }
        let podcasts = dependencies.podcasts
        Task {
            try? await podcasts.setFollowing(showID, following)
            await refreshHome(force: true)
        }
    }

    /// Saves a new Up Next (applied here at once, then synced).
    func saveUpNext(_ ids: [Episode.ID]) {
        guard ids != upNextIDs else { return }
        upNextIDs = ids
        let listening = dependencies.listening
        Task { try? await listening.saveUpNext(ids) }
    }

    private func reloadProgress() async {
        do {
            progress = try await dependencies.listening.allProgress()
            collectionFavorites = try await dependencies.listening.collectionFavorites()
            itemFavorites = try await dependencies.listening.favorites()
            bookmarks = try await dependencies.listening.bookmarks()
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func rebuildItems() {
        let trackItems = tracks.map(MediaItem.init)
        items = trackItems + episodes.map(MediaItem.init) + books.map(MediaItem.init)
        let byID = Dictionary(trackItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        playlists = rawPlaylists.map { playlist in
            let rows = playlist.trackIDs.enumerated().compactMap { index, id in byID[id].map { (index, $0) } }
            return MusicPlaylist(
                id: playlist.id, title: playlist.title, items: rows.map(\.1), revision: playlist.revision,
                positions: rows.map(\.0), lockedPositions: playlist.unsyncedPositions
            )
        }
    }

    private func observe(_ stream: AsyncStream<Void>, _ reload: @escaping @MainActor (LibraryModel) async -> Void) {
        observers.append(Task { [weak self] in
            for await _ in stream {
                guard let self else { return }
                await reload(self)
            }
        })
    }
}
