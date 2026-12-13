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
    /// `GET /v1/me/home` (cached); nil without a server.
    private(set) var home: HomeSnapshot?
    @ObservationIgnored private var homeFetchedAt: Date?
    private(set) var hasLoaded = false
    private(set) var loadError: String?

    private(set) var tracks: [Track] = []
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
        if let catalog = dependencies.catalogService { home = catalog.cachedHome() }
        await reloadAll()
        Task { await refreshHome() }
    }

    /// Refetches home, at most once every `interval` unless forced (offline: keeps the cache).
    func refreshHome(force: Bool = false, interval: TimeInterval = 30) async {
        guard let catalog = dependencies.catalogService else { return }
        if !force, let homeFetchedAt, Date().timeIntervalSince(homeFetchedAt) < interval { return }
        homeFetchedAt = Date()
        if let snapshot = await catalog.home() { home = snapshot }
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
        hasLoaded = true
    }

    // MARK: Mutations

    func add(_ item: MediaItem, toPlaylist id: Playlist.ID) {
        guard item.kind == .music,
              let index = playlists.firstIndex(where: { $0.id == id }),
              !playlists[index].items.contains(where: { $0.id == item.id }) else { return }
        playlists[index].items.append(item)
        let music = dependencies.music
        Task { try? await music.addTrack(item.id, toPlaylist: id) }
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

    /// Records listening for the recents lists, optimistically, then persists it.
    func noteListened(to item: MediaItem) {
        switch item.kind {
        case .music:
            break
        case .podcasts:
            guard !item.creator.isEmpty, recentChannels.first != item.creator else { return }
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

    private func reloadProgress() async {
        do {
            progress = try await dependencies.listening.allProgress()
            collectionFavorites = try await dependencies.listening.collectionFavorites()
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func rebuildItems() {
        let trackItems = tracks.map(MediaItem.init)
        items = trackItems + episodes.map(MediaItem.init) + books.map(MediaItem.init)
        let byID = Dictionary(trackItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        playlists = rawPlaylists.map { playlist in
            MusicPlaylist(id: playlist.id, title: playlist.title, items: playlist.trackIDs.compactMap { byID[$0] }, revision: playlist.revision)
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
