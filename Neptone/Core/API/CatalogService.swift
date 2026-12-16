import Foundation
import GRDB

/// One search or home result. The kinds stay distinct: a book result is never an episode.
enum CatalogHit: Hashable, Sendable {
    case artist(Artist)
    case album(Album)
    case track(Track)
    case playlist(Playlist)
    case show(Show)
    case episode(Episode)
    case book(Book)

    var mediaKind: MediaKind {
        switch self {
        case .artist, .album, .track, .playlist: .music
        case .show, .episode: .podcasts
        case .book: .audiobooks
        }
    }
}

/// `GET /v1/me/home`, cached for offline launches.
struct HomeSnapshot: Hashable, Sendable, Codable {
    struct Continue: Hashable, Sendable, Codable {
        var ref: MediaRef
        var position: TimeInterval
        var updatedAt: Date
    }

    var recentlyAdded: [MediaRef]
    var recentlyPlayed: [MediaRef]
    var continueListening: [Continue]
}

/// Server search and home, falling back to the on-device store when the server can't be
/// reached (offline-first: the store is always readable).
struct CatalogService: Sendable {
    let api: NeptoneAPI
    let database: AppDatabase

    init(http: any AuthenticatedHTTP, database: AppDatabase) {
        api = NeptoneAPI(http: http)
        self.database = database
    }

    struct SearchResult: Hashable, Sendable {
        var hits: [CatalogHit]
        /// True when the server couldn't be reached and these came from the local store.
        var isLocal: Bool
    }

    func search(_ text: String, limit: Int = 50, podcastsOnly: Bool = false) async -> SearchResult {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return SearchResult(hits: [], isLocal: true) }
        do {
            let kinds: [Schemas.SearchKind]? = podcastsOnly ? [.show, .episode] : nil
            let (output, capture) = try await api.call { client in
                try await client.search(query: .init(q: query, kinds: kinds, limit: min(limit, 100)))
            }
            guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
            var hits: [CatalogHit] = []
            for item in try ok.body.json.results {
                if let hit = await hit(item) { hits.append(hit) }
            }
            return SearchResult(hits: hits, isLocal: false)
        } catch {
            return SearchResult(hits: (try? localSearch(query, limit: limit, podcastsOnly: podcastsOnly)) ?? [], isLocal: true)
        }
    }

    /// The last home snapshot, for an instant first paint and offline launches.
    func cachedHome() -> HomeSnapshot? {
        try? database.codable(HomeSnapshot.self, for: .home)
    }

    /// Refreshes the home snapshot; returns the cached one when offline.
    func home() async -> HomeSnapshot? {
        do {
            let (output, capture) = try await api.call { client in try await client.getHome() }
            guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
            let body = try ok.body.json
            let snapshot = HomeSnapshot(
                recentlyAdded: body.recentlyAdded.compactMap(Self.ref),
                recentlyPlayed: body.recentlyPlayed.compactMap(Self.ref),
                continueListening: body.continueListening.compactMap { item in
                    Self.ref(item.item).map { HomeSnapshot.Continue(ref: $0, position: CatalogMapping.seconds(item.positionMs), updatedAt: item.updatedAt) }
                }
            )
            try? database.setCodable(snapshot, for: .home)
            return snapshot
        } catch {
            return try? database.codable(HomeSnapshot.self, for: .home)
        }
    }

    /// `GET /v1/me/inbox` (`new`): unread episodes of followed shows published since the
    /// follow, newest first. Cached; the cached list (or nil) when offline.
    func inbox() async -> [Episode.ID]? {
        do {
            var ids: [Episode.ID] = []
            var cursor: String?
            repeat {
                let (output, capture) = try await api.call { client in
                    try await client.listEpisodeInbox(query: .init(state: .new, cursor: cursor, limit: 100))
                }
                if capture.status == 404 { return nil }
                guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
                let page = try ok.body.json
                ids += page.episodes.map(\.id)
                cursor = page.nextCursor.isEmpty ? nil : page.nextCursor
            } while cursor != nil && ids.count < 500
            try? database.setCodable(ids, for: .episodeInbox)
            return ids
        } catch {
            return cachedInbox()
        }
    }

    func cachedInbox() -> [Episode.ID]? {
        try? database.codable([Episode.ID].self, for: .episodeInbox)
    }

    static func ref(_ item: Schemas.CatalogItem) -> MediaRef? {
        switch item {
        case .musicTrack(let value): MediaRef(.music, value.track.id)
        case .episode(let value): MediaRef(.podcasts, value.episode.id)
        case .book(let value): MediaRef(.audiobooks, value.book.id)
        case .album, .artist, .genre, .show, .playlist, ._unknown: nil
        }
    }

    private func hit(_ item: Schemas.CatalogItem) async -> CatalogHit? {
        switch item {
        case .artist(let value): return .artist(CatalogMapping.artist(value.artist))
        case .album(let value): return .album(CatalogMapping.album(value.album))
        case .musicTrack(let value): return .track(CatalogMapping.track(value.track))
        case .playlist(let value): return .playlist(CatalogMapping.playlist(value.playlist, entries: nil))
        case .show(let value): return .show(CatalogMapping.show(value.show))
        case .episode(let value):
            let title = (try? await database.writer.read { db in try Show.fetchOne(db, key: value.episode.showId)?.title }) ?? nil
            return .episode(CatalogMapping.episode(value.episode, showTitle: title ?? ""))
        case .book(let value):
            // Prefer the stored book: it has the tracks and chapters.
            let stored = try? await database.writer.read { db in try Book.fetchOne(db, key: value.book.id) }
            return .book(stored ?? CatalogMapping.book(value.book, detail: nil))
        case .genre, ._unknown: return nil
        }
    }

    func localSearch(_ query: String, limit: Int, podcastsOnly: Bool = false) throws -> [CatalogHit] {
        let pattern = "%\(query)%"
        return try database.writer.read { db in
            var hits: [CatalogHit] = []
            if !podcastsOnly {
                hits += try Artist.filter(Column("name").like(pattern)).limit(limit).fetchAll(db).map(CatalogHit.artist)
                hits += try Album.filter(Column("title").like(pattern)).limit(limit).fetchAll(db).map(CatalogHit.album)
                hits += try Track.filter(Column("title").like(pattern) || Column("artistName").like(pattern)).limit(limit).fetchAll(db).map(CatalogHit.track)
                hits += try Book.filter(Column("title").like(pattern) || Column("authors").like(pattern)).limit(limit).fetchAll(db).map(CatalogHit.book)
            }
            hits += try Show.filter(Column("title").like(pattern) || Column("author").like(pattern)).limit(limit).fetchAll(db).map(CatalogHit.show)
            hits += try Episode.filter(Column("title").like(pattern)).limit(limit).fetchAll(db).map(CatalogHit.episode)
            return Array(hits.prefix(limit))
        }
    }
}
