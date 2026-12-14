import Foundation

enum LibraryRoute: Hashable {
    case index(LibraryIndex)
    case collection(LibraryCollection)
    case item(String, LibraryCollection)

    var browseKind: MediaKind? {
        switch self {
        case .index(.artists), .index(.albums), .index(.playlists), .index(.artist), .index(.favorites),
             .collection(.songs), .collection(.favoriteSongs), .collection(.album), .collection(.playlist):
            .music
        case .collection(.channel), .collection(.upNext), .collection(.newEpisodes):
            .podcasts
        case .index(.author), .collection(.series):
            .audiobooks
        case .collection(.recentlyAdded(let kind)), .collection(.continueListening(let kind)):
            kind
        case .collection(.single), .item:
            nil
        }
    }
}

enum LibraryIndex: Hashable {
    case artists
    case albums
    case playlists
    /// Favourite songs, artists and albums.
    case favorites
    case artist(String)
    case author(String)

    var title: String {
        switch self {
        case .artists: "Artists"
        case .albums: "Albums"
        case .playlists: "Playlists"
        case .favorites: "Favourites"
        case .artist(let name): name
        case .author(let name): name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Unknown Author" : name
        }
    }
}

enum LibraryCollection: Hashable {
    case songs
    case favoriteSongs
    /// The podcast queue (the server's episode queue).
    case upNext
    /// Unplayed episodes of every show (the episode inbox).
    case newEpisodes
    /// From the server's home: newest additions and items in progress, per kind.
    case recentlyAdded(MediaKind)
    case continueListening(MediaKind)
    case album(artist: String, title: String)
    case playlist(String)
    case channel(String)
    case series(author: String, title: String)
    case single(String)

    var previewSymbol: String {
        switch self {
        case .upNext: "text.line.first.and.arrowtriangle.forward"
        case .newEpisodes: MediaKind.podcasts.icon
        case .favoriteSongs: "heart"

        case .recentlyAdded: "sparkles"
        case .continueListening: "play.circle"
        default: "music.note.list"
        }
    }

    func upcomingItems(after item: MediaItem, in items: [MediaItem]) -> [MediaItem] {
        if item.kind == .audiobooks {
            guard case .series = self else { return [] }
        }
        return Array(items.drop { $0.id != item.id }.dropFirst())
    }
}

struct LibraryLink: Identifiable {
    let title: String
    var subtitle: String?
    var artwork: ArtworkRef?
    var icon: String?
    var count: Int?
    let route: LibraryRoute

    var id: LibraryRoute { route }
}

struct LibraryCatalog {
    let items: [MediaItem]
    let playlists: [MusicPlaylist]
    let recentChannels: [String]
    var favorites: Set<CollectionFavorite> = []
    var favoriteRefs: Set<MediaRef> = []
    var recentlyAdded: [MediaItem] = []
    var continueListening: [MediaItem] = []
    var upNext: [MediaItem] = []
    var newEpisodes: [MediaItem] = []

    var musicLinks: [LibraryLink] {
        var links = [
            LibraryLink(title: "Artists", icon: "music.mic", count: artists.count, route: .index(.artists)),
            LibraryLink(title: "Albums", icon: "square.stack", count: albums.count, route: .index(.albums)),
            LibraryLink(title: "Songs", icon: "music.note", count: items.count, route: .collection(.songs)),
            LibraryLink(title: "Playlists", icon: "music.note.list", count: playlists.count, route: .index(.playlists))
        ]
        let favorites = favoriteLinks
        if !favorites.isEmpty {
            links.append(LibraryLink(title: "Favourites", icon: "heart", count: favorites.count, route: .index(.favorites)))
        }
        return links
    }

    /// Favourite artists, then favourite albums, each alphabetical. Favourites whose items
    /// aren't in the library (yet) are left out.
    var favoriteLinks: [LibraryLink] {
        let artistLinks = artists.filter { link in
            guard case .index(.artist(let name)) = link.route else { return false }
            return items.contains { $0.creator == name && $0.artistID.map { favorites.contains(CollectionFavorite(collection: .artist, id: $0)) } == true }
        }
        let albumLinks = albums.filter { link in
            guard case .collection(.album(let artist, let title)) = link.route else { return false }
            return items.contains { $0.creator == artist && $0.collectionTitle == title && $0.albumID.map { favorites.contains(CollectionFavorite(collection: .album, id: $0)) } == true }
        }
        let songs = favoriteSongs
        let songLink = songs.isEmpty ? [] : [LibraryLink(title: "Songs", subtitle: countLabel(songs.count, singular: "song"), icon: "music.note", route: .collection(.favoriteSongs))]
        return songLink + artistLinks + albumLinks
    }

    var favoriteSongs: [MediaItem] {
        items.filter { favoriteRefs.contains($0.ref) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// The server id of an album collection or an artist index, from its tracks.
    func albumID(of collection: LibraryCollection) -> String? {
        guard case .album = collection else { return nil }
        return items(in: collection).lazy.compactMap(\.albumID).first
    }

    func artistID(named name: String) -> String? {
        items.lazy.filter { $0.creator == name }.compactMap(\.artistID).first
    }

    var authors: [LibraryLink] {
        creators.map { name, books in
            // Keep the original key for filtering, even if a real author
            // happens to have the same name as the placeholder.
            let index = LibraryIndex.author(name)
            return LibraryLink(
                title: index.title,
                subtitle: countLabel(books.count, singular: "book"),
                icon: "person",
                route: .index(index)
            )
        }
    }

    var channels: [LibraryLink] {
        let alphabetized = creators.map { name, episodes in
            LibraryLink(
                title: name,
                subtitle: countLabel(episodes.count, singular: "episode"),
                artwork: episodes.max(by: { $0.releaseOrder < $1.releaseOrder })?.artwork,
                route: .collection(.channel(name))
            )
        }
        var unplayed = Dictionary(uniqueKeysWithValues: alphabetized.map { ($0.title, $0) })
        let recent = recentChannels.compactMap { unplayed.removeValue(forKey: $0) }
        return recent + alphabetized.filter { unplayed[$0.title] != nil }
    }

    func searchLinks(for kind: MediaKind) -> [LibraryLink] {
        switch kind {
        case .music: artists + albums + playlistLinks
        case .podcasts: channels
        case .audiobooks:
            authors + sortedLinks(groupedCollections(in: items) { .series(author: $0, title: $1) })
        }
    }

    func links(in index: LibraryIndex) -> [LibraryLink] {
        switch index {
        case .artists: return artists
        case .albums: return albums
        case .playlists: return playlistLinks
        case .favorites: return favoriteLinks
        case .artist(let name):
            return sortedLinks(groupedCollections(in: items.filter { $0.creator == name }) {
                .album(artist: $0, title: $1)
            })
        case .author(let name):
            let books = items.filter { $0.creator == name }
            let series = groupedCollections(in: books) { .series(author: $0, title: $1) }
            let standalone = books.filter { $0.collectionTitle == nil }.map {
                LibraryLink(
                    title: $0.title,
                    subtitle: $0.subtitle,
                    artwork: $0.artwork,
                    route: .item($0.id, .single($0.id))
                )
            }
            return sortedLinks(series + standalone)
        }
    }

    func searchLinks(in index: LibraryIndex) -> [LibraryLink] {
        switch index {
        case .artists: artists + albums
        case .author:
            links(in: index).filter { link in
                if case .item = link.route { return false }
                return true
            }
        default: links(in: index)
        }
    }

    func items(in index: LibraryIndex) -> [MediaItem] {
        switch index {
        case .artist(let name), .author(let name):
            items.filter { $0.creator == name }
        case .playlists:
            items.filter { item in playlists.contains { $0.items.contains(item) } }
        default: items
        }
    }

    func title(of collection: LibraryCollection) -> String {
        switch collection {
        case .songs: "Songs"
        case .favoriteSongs: "Favourite Songs"
        case .upNext: "Up Next"
        case .newEpisodes: "New Episodes"
        case .recentlyAdded: "Recently Added"
        case .continueListening: "Continue Listening"
        case .album(_, let title), .channel(let title), .series(_, let title): title
        case .playlist(let id): playlists.first { $0.id == id }?.title ?? "Playlist"
        case .single(let id): items.first { $0.id == id }?.title ?? "Book"
        }
    }

    func items(in collection: LibraryCollection) -> [MediaItem] {
        switch collection {
        case .songs:
            items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .favoriteSongs:
            favoriteSongs
        case .upNext:
            upNext
        case .newEpisodes:
            newEpisodes
        case .recentlyAdded:
            recentlyAdded
        case .continueListening:
            continueListening
        case .album(let artist, let title), .series(let artist, let title):
            items.filter { $0.creator == artist && $0.collectionTitle == title }
                .sorted { $0.number < $1.number }
        case .playlist(let id):
            playlists.first { $0.id == id }?.items ?? []
        case .channel(let name):
            items.filter { $0.creator == name }.sorted { $0.releaseOrder > $1.releaseOrder }
        case .single(let id):
            items.filter { $0.id == id }
        }
    }

    func source(for item: MediaItem) -> LibraryCollection {
        switch item.kind {
        case .music:
            if let title = item.collectionTitle { return .album(artist: item.creator, title: title) }
            return .single(item.id)
        case .podcasts:
            return .channel(item.creator)
        case .audiobooks:
            if let title = item.collectionTitle { return .series(author: item.creator, title: title) }
            return .single(item.id)
        }
    }

    private var creators: [(name: String, items: [MediaItem])] {
        Dictionary(grouping: items, by: \.creator)
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { (name: $0.key, items: $0.value) }
    }

    private var artists: [LibraryLink] {
        creators.map { name, tracks in
            let albumCount = Set(tracks.compactMap(\.collectionTitle)).count
            return LibraryLink(
                title: name,
                subtitle: countLabel(albumCount, singular: "album"),
                artwork: tracks.first?.artwork,
                route: .index(.artist(name))
            )
        }
    }

    private var albums: [LibraryLink] {
        sortedLinks(groupedCollections(in: items) { .album(artist: $0, title: $1) })
    }

    private var playlistLinks: [LibraryLink] {
        playlists.map {
            LibraryLink(
                title: $0.title,
                subtitle: countLabel($0.items.count, singular: "song"),
                artwork: $0.items.first?.artwork,
                icon: "music.note.list",
                route: .collection(.playlist($0.id))
            )
        }
    }

    private func groupedCollections(
        in items: [MediaItem],
        source: (String, String) -> LibraryCollection
    ) -> [LibraryLink] {
        let pairs = items.compactMap { item in
            item.collectionTitle.map { (source(item.creator, $0), item) }
        }
        return Dictionary(grouping: pairs, by: \.0).compactMap { collection, group in
            guard let first = group.min(by: { $0.1.number < $1.1.number })?.1 else { return nil }
            let subtitle = first.kind == .audiobooks
                ? countLabel(group.count, singular: "book")
                : first.creator
            return LibraryLink(
                title: first.collectionTitle ?? first.title,
                subtitle: subtitle,
                artwork: first.artwork,
                route: .collection(collection)
            )
        }
    }

    private func sortedLinks(_ links: [LibraryLink]) -> [LibraryLink] {
        links.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

extension LibraryCatalog {
    @MainActor
    init(session: ListeningSession, kind: MediaKind) {
        self.init(
            items: session.library.filter { $0.kind == kind },
            playlists: kind == .music ? session.playlists : [],
            recentChannels: kind == .podcasts ? session.recentChannels : [],
            favorites: kind == .music ? session.libraryModel.collectionFavorites : [],
            favoriteRefs: kind == .music ? session.libraryModel.itemFavorites : [],
            recentlyAdded: session.libraryModel.home.map { session.libraryModel.homeItems($0.recentlyAdded, kind: kind) } ?? [],
            continueListening: (session.libraryModel.home.map { session.libraryModel.homeItems($0.continueListening.map(\.ref), kind: kind) } ?? [])
                .filter { session.libraryModel.progress[$0.ref]?.isFinished != true },
            upNext: kind == .podcasts ? session.upNextItems : [],
            newEpisodes: kind == .podcasts ? session.libraryModel.newEpisodes : []
        )
    }
}

func countLabel(_ count: Int, singular: String) -> String {
    "\(count) \(singular)\(count == 1 ? "" : "s")"
}

extension MediaItem {
    func matchesLibrarySearch(_ term: String) -> Bool {
        [title, creator, collectionTitle ?? "", subtitle].contains {
            $0.localizedStandardContains(term)
        } || matchingChapter(inLibrarySearch: term) != nil
    }

    func matchingChapter(inLibrarySearch term: String) -> String? {
        for (index, chapter) in chapters.enumerated() {
            let label = "Chapter \(index + 1) · \(chapter.title)"
            if label.localizedStandardContains(term) { return label }
        }
        return nil
    }
}
