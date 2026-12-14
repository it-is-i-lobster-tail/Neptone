import Foundation
import GRDB
import OpenAPIRuntime

/// Catalog facts the API layer needs to translate domain writes into wire requests (a book's
/// tracks for a timeline position, an episode's edition, a show's title).
protocol CatalogLookup: Sendable {
    func book(_ id: Book.ID) async -> Book?
    func episode(_ id: Episode.ID) async -> Episode?
    func showTitle(_ id: Show.ID) async -> String?
    func playlist(_ id: Playlist.ID) async -> Playlist?
    /// Server playlists whose local copy was released ("use the server's version"): revision
    /// cleared, no local edits left.
    func releasedPlaylistIDs() async -> [Playlist.ID]
    /// Kinds the change feed has delivered (`SyncKind` raw values); see `AppDatabase.Key.feedKinds`.
    func feedKinds() async -> Set<String>
    func noteFeedKinds(_ kinds: Set<String>) async
    /// `GET /v1/me` `features`; nil before the first successful call.
    func serverFeatures() async -> Set<String>?
    func listOnlyKinds() async -> Set<String>
    func noteListOnlyKinds(_ kinds: Set<String>) async
    /// Marks (true) or reads-and-clears (`takeSnapshotProbe`) a full snapshot.
    func noteFullSnapshot() async
    func takeSnapshotProbe() async -> Bool
}

extension CatalogLookup {
    func releasedPlaylistIDs() async -> [Playlist.ID] { [] }
    func feedKinds() async -> Set<String> { [] }
    func noteFeedKinds(_ kinds: Set<String>) async {}
    func serverFeatures() async -> Set<String>? { nil }
    func listOnlyKinds() async -> Set<String> { [] }
    func noteListOnlyKinds(_ kinds: Set<String>) async {}
    func noteFullSnapshot() async {}
    func takeSnapshotProbe() async -> Bool { false }
}

struct StoreCatalogLookup: CatalogLookup {
    let database: AppDatabase

    func book(_ id: Book.ID) async -> Book? { try? await database.writer.read { db in try Book.fetchOne(db, key: id) } }
    func episode(_ id: Episode.ID) async -> Episode? { try? await database.writer.read { db in try Episode.fetchOne(db, key: id) } }
    func showTitle(_ id: Show.ID) async -> String? { try? await database.writer.read { db in try Show.fetchOne(db, key: id)?.title } }
    func playlist(_ id: Playlist.ID) async -> Playlist? { try? await database.writer.read { db in try Playlist.fetchOne(db, key: id) } }
    func releasedPlaylistIDs() async -> [Playlist.ID] {
        (try? await database.writer.read { db in
            let edited = try SyncEngine.playlistsWithLocalEdits(in: db)
            return try Playlist.filter(Column("revision") == nil).fetchAll(db).map(\.id)
                .filter { !$0.hasPrefix("local-") && !edited.contains($0) }
        }) ?? []
    }
    /// Kinds the feed has been seen to deliver.
    func feedKinds() async -> Set<String> { (try? database.codable(Set<String>.self, for: .feedKinds)) ?? [] }
    func noteFeedKinds(_ kinds: Set<String>) async {
        let known = await feedKinds()
        if !kinds.isSubset(of: known) { try? database.setCodable(known.union(kinds), for: .feedKinds) }
        let listOnly = await listOnlyKinds()
        if !listOnly.isDisjoint(with: kinds) { try? database.setCodable(listOnly.subtracting(kinds), for: .listOnlyKinds) }
    }
    func serverFeatures() async -> Set<String>? { (try? database.codable(ServerAccount.self, for: .account))?.features }
    func listOnlyKinds() async -> Set<String> { (try? database.codable(Set<String>.self, for: .listOnlyKinds)) ?? [] }
    func noteListOnlyKinds(_ kinds: Set<String>) async {
        let known = await listOnlyKinds()
        guard !kinds.isSubset(of: known) else { return }
        try? database.setCodable(known.union(kinds), for: .listOnlyKinds)
    }
    func noteFullSnapshot() async { try? database.setValue("1", for: .snapshotProbe) }
    func takeSnapshotProbe() async -> Bool {
        guard (try? database.value(for: .snapshotProbe)) != nil else { return false }
        try? database.setValue(nil, for: .snapshotProbe)
        return true
    }
}

/// Runs one generated-client call with its response metadata captured, and maps failures to
/// `RemoteAPIError`.
struct NeptoneAPI: Sendable {
    let client: Client

    init(http: any AuthenticatedHTTP) {
        client = .neptone(http)
    }

    func call<Output: Sendable>(_ operation: (Client) async throws -> Output) async throws -> (Output, ResponseCapture) {
        let capture = ResponseCapture()
        do {
            let output = try await ResponseCapture.$current.withValue(capture) { try await operation(client) }
            return (output, capture)
        } catch {
            throw Self.map(error)
        }
    }

    /// Transport failures (no HTTP response) and decoding failures.
    static func map(_ error: any Error) -> RemoteAPIError {
        if let error = error as? RemoteAPIError { return error }
        let underlying = (error as? ClientError)?.underlyingError ?? error
        switch underlying {
        case let error as RemoteAPIError: return error
        case let error as AuthenticatedHTTPError:
            switch error {
            case .notEnrolled: return .unauthorized
            case .certificateExpired, .handshakeRefused: return .reenrollRequired
            case .network(let message): return .transient(message)
            }
        case is CancellationError: return .transient("cancelled")
        default:
            if let client = error as? ClientError {
                return .transient("\(client.operationID): \(underlying)")
            }
            return .transient(String(describing: underlying))
        }
    }

    /// An error response, by `Problem.code` first and status second.
    static func error(for problem: APIProblem) -> RemoteAPIError {
        switch (problem.status, problem.code) {
        case (_, "device_denied"): return .deviceRevoked
        case (_, "account_disabled"): return .accountDisabled
        case (_, "device_expired"), (_, "stream_ended"): return .reenrollRequired
        case (401, _): return .unauthorized
        case (404, _): return .notFound
        case (410, "creation_deleted"): return .rejected(status: 410, code: problem.code)
        case (410, _), (_, "cursor_expired"): return .cursorExpired
        case (412, _): return .staleRevision(current: nil)
        case (409, "idempotency_in_progress"), (429, _), (408, _): return .transient(problem.description)
        case (500..., _): return .transient(problem.description)
        case (403, _) where problem.code.isEmpty: return .deviceRevoked
        default: return .rejected(status: problem.status, code: problem.code)
        }
    }

    static func newIdempotencyKey() -> String { UUID().uuidString.lowercased() }

    static func failure(_ capture: ResponseCapture) -> RemoteAPIError {
        error(for: capture.problem)
    }
}

/// `RemoteAPI` over the generated NeptoneD client.
struct LiveRemoteAPI: RemoteAPI {
    let api: NeptoneAPI
    let catalog: any CatalogLookup
    /// Concurrent detail fetches (book tracks, playlist entries) while applying a page.
    var detailConcurrency = 6
    var clock: @Sendable () -> Date = { Date() }

    init(http: any AuthenticatedHTTP, catalog: any CatalogLookup) {
        api = NeptoneAPI(http: http)
        self.catalog = catalog
    }

    // MARK: Change feed

    /// Kinds reconciled from list routes until the feed is seen to carry them.
    static let listReconciledKinds: Set<String> = ["book", "show", "episode", "playlist", "favourite", "book_progress", "episode_progress", "book_bookmark"]

    /// Kind-level detection from `GET /v1/me`: a server that reports its modules in `features`
    /// implements the contract that carries each enabled module's kinds in `/v1/sync`, so those
    /// kinds come from the feed straight away instead of after their first change. A module
    /// missing from `features` isn't configured, so its list route isn't asked either. Before
    /// the first `/me` (nil) only observed kinds count.
    static func feedKinds(forFeatures features: Set<String>?) -> Set<String> {
        // Enabled modules arrive through the feed; disabled ones have nothing to list.
        guard let features, !features.isEmpty else { return [] }
        return listReconciledKinds
    }

    func fetchChanges(since cursor: String?, limit: Int) async throws -> ChangePage {
        let (output, capture) = try await api.call { client in
            try await client.syncChanges(query: .init(cursor: cursor, limit: min(max(limit, 1), 500)))
        }
        guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
        let page = try ok.body.json

        var shows: [Show.ID: String] = [:]
        var bookIDs: [String] = []
        var playlistIDs: [String] = []
        // Feature detection: a kind that shows up in the feed is taken from the feed from then
        // on, and its list route is no longer reconciled (`fetchAccountState`).
        let delivered = Set(page.changes.map(\.kind.rawValue)).intersection(Self.listReconciledKinds)
        if !delivered.isEmpty { await catalog.noteFeedKinds(delivered) }
        if page.fullSnapshot { await catalog.noteFullSnapshot() }
        for change in page.changes where change.op == .upsert {
            switch change.item {
            case .show(let item): shows[item.show.id] = item.show.title
            // A current server sends the tracks with the book; an older one needs the detail.
            case .book(let item) where item.book.tracks == nil: bookIDs.append(item.book.id)
            // A playlist upsert is a summary: fetch its entries unless this revision is known.
            case .playlist(let item):
                if await catalog.playlist(item.playlist.id)?.revision != item.playlist.revision { playlistIDs.append(item.playlist.id) }
            default: break
            }
        }
        let books = try await details(bookIDs) { id in try await bookDetail(id) }
        let playlists = try await details(playlistIDs) { id in try await playlistDetail(id) }

        var upserts: [CatalogEntity] = []
        var deletions: [EntityKey] = []
        var pageBooks: [Book.ID: Book] = [:]
        for change in page.changes {
            switch change.op {
            case .upsert:
                if let favourite = change.favourite {
                    if let ref = CatalogMapping.favoriteRef(kind: favourite.kind, id: favourite.id) { upserts.append(.favorite(ref)) }
                    if let collection = CatalogMapping.collectionFavorite(kind: favourite.kind, id: favourite.id) { upserts.append(.collectionFavorite(collection)) }
                    continue
                }
                guard let item = change.item else { continue }
                switch item {
                case .artist(let value): upserts.append(.artist(CatalogMapping.artist(value.artist)))
                case .album(let value): upserts.append(.album(CatalogMapping.album(value.album)))
                case .musicTrack(let value): upserts.append(.track(CatalogMapping.track(value.track)))
                case .genre, ._unknown: break
                case .show(let value): upserts.append(.show(CatalogMapping.show(value.show)))
                case .episode(let value):
                    let title = await showTitle(value.episode.showId, known: shows)
                    upserts.append(.episode(CatalogMapping.episode(value.episode, showTitle: title)))
                case .book(let value):
                    let book = CatalogMapping.book(value.book, detail: books[value.book.id] ?? nil)
                    pageBooks[book.id] = book
                    upserts.append(.book(book))
                case .bookProgress(let value):
                    let state = value.bookProgress
                    let book: Book? = if let known = pageBooks[state.bookId] { known } else { await catalog.book(state.bookId) }
                    upserts.append(.progress(CatalogMapping.bookProgress(state, book: book)))
                case .episodeProgress(let value):
                    upserts.append(.progress(CatalogMapping.episodeProgress(value.episodeProgress)))
                case .bookBookmark(let value):
                    let mark = value.bookBookmark
                    let book: Book? = if let known = pageBooks[mark.bookId] { known } else { await catalog.book(mark.bookId) }
                    let start = book?.tracks.first { $0.id == mark.trackId }?.start ?? 0
                    upserts.append(.bookmark(BookmarkRecord(id: mark.id, kind: .audiobooks, itemID: mark.bookId, position: start + CatalogMapping.seconds(mark.positionMs), note: mark.label, createdAt: clock())))
                case .episodeBookmark(let value):
                    let mark = value.episodeBookmark
                    upserts.append(.bookmark(BookmarkRecord(id: mark.id, kind: .podcasts, itemID: mark.episodeId, position: CatalogMapping.seconds(mark.positionMs), note: mark.label, createdAt: clock())))
                case .episodeQueue(let value):
                    upserts.append(.episodeQueue(revision: value.episodeQueue.revision, episodeIDs: value.episodeQueue.episodeIds))
                case .playlist(let value):
                    let id = value.playlist.id
                    if let fetched = playlists[id] {
                        // Gone between the change and the fetch: a delete follows; drop it now.
                        if let detail = fetched { upserts.append(.playlist(CatalogMapping.playlist(detail))) } else { deletions.append(EntityKey(type: .playlist, id: id)) }
                    } else if let local = await catalog.playlist(id) {
                        // Same revision as ours (our own write echoed back): keep the entries.
                        var renamed = local
                        renamed.title = value.playlist.name
                        upserts.append(.playlist(renamed))
                    }
                }
            case ._unknown:
                continue
            case .delete:
                guard let type = CatalogMapping.entityType(change.kind) else { continue }
                if type == .favorite {
                    // `<kind>:<id>` on the wire.
                    let parts = change.id.split(separator: ":", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let kind = Schemas.FavouriteKind(rawValue: parts[0]) else { continue }
                    if let collection = CatalogMapping.collectionFavorite(kind: kind, id: parts[1]) {
                        deletions.append(EntityKey(type: .collectionFavorite, id: collection.key))
                        continue
                    }
                    guard let ref = CatalogMapping.favoriteRef(kind: kind, id: parts[1]) else { continue }
                    deletions.append(EntityKey(type: .favorite, id: ref.description))
                } else if type == .progress {
                    let kind: MediaKind = change.kind == .bookProgress ? .audiobooks : .podcasts
                    deletions.append(EntityKey(type: .progress, id: MediaRef(kind, change.id).description))
                } else {
                    deletions.append(EntityKey(type: type, id: change.id))
                }
            }
        }
        return ChangePage(upserts: upserts, deletions: deletions, nextCursor: page.nextCursor, hasMore: page.hasMore, isFullSnapshot: page.fullSnapshot)
    }

    private func showTitle(_ id: Show.ID, known: [Show.ID: String]) async -> String {
        if let title = known[id] { return title }
        if let title = await catalog.showTitle(id) { return title }
        if let (output, _) = try? await api.call({ client in try await client.getShow(path: .init(id: id)) }),
           case .ok(let ok) = output, let show = try? ok.body.json {
            return show.title
        }
        return ""
    }

    private func bookDetail(_ id: String) async throws -> Schemas.BookDetail? {
        let (output, capture) = try await api.call { client in try await client.getBook(path: .init(id: id)) }
        switch output {
        case .ok(let ok): return try ok.body.json
        case .notFound: return nil
        default: throw NeptoneAPI.failure(capture)
        }
    }

    private func playlistDetail(_ id: String) async throws -> Schemas.Playlist? {
        let (output, capture) = try await api.call { client in try await client.getPlaylist(path: .init(id: id)) }
        switch output {
        case .ok(let ok): return try ok.body.json
        case .notFound: return nil
        default: throw NeptoneAPI.failure(capture)
        }
    }

    private func details<T: Sendable>(_ ids: [String], fetch: @escaping @Sendable (String) async throws -> T?) async throws -> [String: T?] {
        guard !ids.isEmpty else { return [:] }
        return try await withThrowingTaskGroup(of: (String, T?).self) { group in
            var results: [String: T?] = [:]
            var iterator = ids.makeIterator()
            for _ in 0..<min(detailConcurrency, ids.count) {
                if let id = iterator.next() { group.addTask { (id, try await fetch(id)) } }
            }
            while let (id, value) = try await group.next() {
                results[id] = value
                if let next = iterator.next() { group.addTask { (next, try await fetch(next)) } }
            }
            return results
        }
    }

    // MARK: Listening state

    func fetchAccountState() async throws -> AccountSnapshot {
        var snapshot = AccountSnapshot()
        let (output, capture) = try await api.call { client in try await client.listContinueListening() }
        guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
        let continuing = try ok.body.json

        // Which kinds to take from the feed: those it has delivered, plus (kind-level detection)
        // every kind `/v1/me` features vouch for. After a full snapshot that left a vouched kind
        // out, its list is asked once: items there mean an older server whose feed doesn't
        // carry the kind, and it stays list-reconciled until the feed delivers it.
        let observed = await catalog.feedKinds()
        let vouched = Self.feedKinds(forFeatures: await catalog.serverFeatures()).subtracting(await catalog.listOnlyKinds())
        let probing = await catalog.takeSnapshotProbe()
        var listOnly: Set<String> = []
        func fromFeed(_ kind: String) -> Bool {
            observed.contains(kind) || (vouched.contains(kind) && !probing)
        }
        if !fromFeed("book") {
            snapshot.books = try await allBooks()
            if !(snapshot.books ?? []).isEmpty, !observed.contains("book") { listOnly.insert("book") }
        }
        if !fromFeed("playlist") {
            snapshot.playlists = try await allPlaylists()
            if !(snapshot.playlists ?? []).isEmpty, !observed.contains("playlist") { listOnly.insert("playlist") }
        } else {
            for id in await catalog.releasedPlaylistIDs() {
                snapshot.refetchedPlaylists[id] = try await playlistDetail(id).map(CatalogMapping.playlist)
            }
        }
        if !fromFeed("favourite"), let favourites = try await allFavourites() {
            snapshot.favorites = Set(favourites.compactMap { CatalogMapping.favoriteRef(kind: $0.kind, id: $0.id) })
            snapshot.collectionFavorites = Set(favourites.compactMap { CatalogMapping.collectionFavorite(kind: $0.kind, id: $0.id) })
            if !favourites.isEmpty, !observed.contains("favourite") { listOnly.insert("favourite") }
        }
        if !fromFeed("book_bookmark"), let bookmarks = try await allBookmarks(books: snapshot.books) {
            snapshot.bookmarks = bookmarks
            if !bookmarks.isEmpty, !observed.contains("book_bookmark") { listOnly.insert("book_bookmark") }
        }
        if !fromFeed("show") || !fromFeed("episode"), let (shows, episodes) = try await allPodcasts() {
            snapshot.shows = shows
            snapshot.episodes = episodes
            if !shows.isEmpty, !observed.contains("show") { listOnly.insert("show") }
            if !episodes.isEmpty, !observed.contains("episode") { listOnly.insert("episode") }
        }
        let bookProgressFromFeed = fromFeed("book_progress") && !listOnly.contains("book")
        let episodeProgressFromFeed = fromFeed("episode_progress") && !listOnly.contains("episode")
        if !bookProgressFromFeed, !continuing.books.isEmpty, !observed.contains("book_progress"), probing { listOnly.insert("book_progress") }
        if !episodeProgressFromFeed, !(continuing.episodes ?? []).isEmpty, !observed.contains("episode_progress"), probing { listOnly.insert("episode_progress") }
        if !listOnly.isEmpty { await catalog.noteListOnlyKinds(listOnly) }

        let now = clock()
        let books = Dictionary((snapshot.books ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for item in continuing.books where !bookProgressFromFeed {
            let book: Book? = if let known = books[item.bookId] { known } else { await catalog.book(item.bookId) }
            snapshot.progress.append(CatalogMapping.bookProgress(item.position, book: book, bookID: item.bookId, updatedAt: now))
        }
        for item in continuing.episodes ?? [] where !episodeProgressFromFeed {
            snapshot.progress.append(CatalogMapping.episodeProgress(item.position, episodeID: item.episodeId, updatedAt: now))
        }
        return snapshot
    }

    /// Pages through a list until `next_cursor` is empty. A 404 means the kind isn't
    /// configured on this server (nil).
    private func pages<Page: Sendable>(
        _ fetch: @escaping (String?) async throws -> (Page?, String)
    ) async throws -> [Page]? {
        var cursor: String?
        var all: [Page] = []
        repeat {
            let (page, next) = try await fetch(cursor)
            guard let page else { return nil }
            all.append(page)
            cursor = next.isEmpty ? nil : next
        } while cursor != nil
        return all
    }

    private func allBooks() async throws -> [Book]? {
        let summaries = try await pages { cursor -> ([Schemas.Book]?, String) in
            let (output, capture) = try await api.call { client in try await client.listBooks(query: .init(cursor: cursor, limit: 100)) }
            switch output {
            case .ok(let ok): let page = try ok.body.json; return (page.books, page.nextCursor)
            default:
                if capture.status == 404 { return (nil, "") }
                throw NeptoneAPI.failure(capture)
            }
        }?.flatMap { $0 }
        guard let summaries else { return nil }
        // Tracks and chapters come from the detail route; reuse what the store has unless the
        // book is new or changed.
        var needDetail: [String] = []
        var known: [String: Book] = [:]
        for summary in summaries {
            if let local = await catalog.book(summary.id), !local.tracks.isEmpty, local.title == summary.title, local.isAvailable == summary.available {
                known[summary.id] = local
            } else {
                needDetail.append(summary.id)
            }
        }
        let details = try await details(needDetail) { id in try await bookDetail(id) }
        return summaries.map { summary in
            if let local = known[summary.id] { return local }
            return CatalogMapping.book(summary, detail: details[summary.id] ?? nil)
        }
    }

    private func allPlaylists() async throws -> [Playlist]? {
        let summaries = try await pages { cursor -> ([Schemas.PlaylistSummary]?, String) in
            let (output, capture) = try await api.call { client in try await client.listPlaylists(query: .init(cursor: cursor, limit: 100)) }
            switch output {
            case .ok(let ok): let page = try ok.body.json; return (page.playlists, page.nextCursor)
            default:
                if capture.status == 404 { return (nil, "") }
                throw NeptoneAPI.failure(capture)
            }
        }?.flatMap { $0 }
        guard let summaries else { return nil }
        var result: [Playlist] = []
        var needDetail: [String] = []
        var known: [String: Playlist] = [:]
        for summary in summaries {
            if let local = await catalog.playlist(summary.id), local.revision == summary.revision { known[summary.id] = local } else { needDetail.append(summary.id) }
        }
        let details = try await details(needDetail) { id in try await playlistDetail(id) }
        for summary in summaries {
            if let local = known[summary.id] {
                result.append(local)
            } else if let detail = details[summary.id] ?? nil {
                result.append(CatalogMapping.playlist(detail))
            }
        }
        return result
    }

    /// `GET /me/bookmarks` (every kind in one response); nil when the server has no bookmarks.
    private func allBookmarks(books: [Book]?) async throws -> [BookmarkRecord]? {
        let (output, capture) = try await api.call { client in try await client.listBookmarks() }
        guard case .ok(let ok) = output else {
            if capture.status == 404 { return nil }
            throw NeptoneAPI.failure(capture)
        }
        let list = try ok.body.json
        let known = Dictionary((books ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var records: [BookmarkRecord] = []
        for mark in list.bookmarks {
            let book: Book? = if let book = known[mark.bookId] { book } else { await catalog.book(mark.bookId) }
            let start = book?.tracks.first { $0.id == mark.trackId }?.start ?? 0
            records.append(BookmarkRecord(id: mark.id, kind: .audiobooks, itemID: mark.bookId, position: start + CatalogMapping.seconds(mark.positionMs), note: mark.label, createdAt: clock()))
        }
        for mark in list.episodeBookmarks ?? [] {
            records.append(BookmarkRecord(id: mark.id, kind: .podcasts, itemID: mark.episodeId, position: CatalogMapping.seconds(mark.positionMs), note: mark.label, createdAt: clock()))
        }
        return records
    }

    private func allFavourites() async throws -> [Schemas.Favourite]? {
        let favourites = try await pages { cursor -> ([Schemas.Favourite]?, String) in
            let (output, capture) = try await api.call { client in try await client.listFavourites(query: .init(cursor: cursor, limit: 100)) }
            switch output {
            case .ok(let ok): let page = try ok.body.json; return (page.favourites, page.nextCursor)
            default:
                if capture.status == 404 { return (nil, "") }
                throw NeptoneAPI.failure(capture)
            }
        }?.flatMap { $0 }
        return favourites
    }

    private func allPodcasts() async throws -> ([Show], [Episode])? {
        let shows = try await pages { cursor -> ([Schemas.Show]?, String) in
            let (output, capture) = try await api.call { client in try await client.listShows(query: .init(cursor: cursor, limit: 100)) }
            switch output {
            case .ok(let ok): let page = try ok.body.json; return (page.shows, page.nextCursor)
            default:
                if capture.status == 404 { return (nil, "") }
                throw NeptoneAPI.failure(capture)
            }
        }?.flatMap { $0 }
        guard let shows else { return nil }
        var episodes: [Episode] = []
        for show in shows {
            let list = try await pages { cursor -> ([Schemas.Episode]?, String) in
                let (output, capture) = try await api.call { client in
                    try await client.listShowEpisodes(path: .init(id: show.id), query: .init(cursor: cursor, limit: 100))
                }
                switch output {
                case .ok(let ok): let page = try ok.body.json; return (page.episodes, page.nextCursor)
                case .notFound: return ([], "")
                default: throw NeptoneAPI.failure(capture)
                }
            }?.flatMap { $0 } ?? []
            episodes += list.map { CatalogMapping.episode($0, showTitle: show.title) }
        }
        return (shows.map(CatalogMapping.show), episodes)
    }

    // MARK: Mutations

    func prepareBookmark(_ mutation: OutboxMutation) async throws -> Data? {
        guard case .createBookmark(let ref, let position, let note, _) = mutation else { return nil }
        let body: Schemas.BookmarkCreate
        switch ref.kind {
        case .audiobooks:
            guard let book = await catalog.book(ref.id), let (track, offset) = book.trackPosition(at: position) else { throw RemoteAPIError.notFound }
            body = .BookBookmarkCreate(.init(bookId: ref.id, trackId: track.id, positionMs: CatalogMapping.milliseconds(offset), mediaRevision: track.audioVersion, label: note))
        case .podcasts:
            guard let edition = await catalog.episode(ref.id)?.editionID else { throw RemoteAPIError.notFound }
            body = .EpisodeBookmarkCreate(.init(episodeId: ref.id, editionId: edition, positionMs: CatalogMapping.milliseconds(position), label: note))
        case .music:
            throw RemoteAPIError.rejected(status: 400, code: "bookmarks_not_supported_for_music")
        }
        return try JSONEncoder().encode(body)
    }

    func sendCreation(_ mutation: OutboxMutation, request: CreationRequest) async throws -> MutationReceipt {
        let key = request.id.uuidString.lowercased()
        switch mutation {
        case .createPlaylist(_, let name, let trackIDs):
            let body = Schemas.PlaylistCreate(name: name, trackIds: trackIDs.isEmpty ? nil : trackIDs)
            let value: Schemas.Playlist
            if request.durable {
                let (output, capture) = try await api.call { client in
                    try await client.createDurablePlaylist(headers: .init(idempotencyKey: key), body: .json(body))
                }
                guard case .created(let created) = output else { throw NeptoneAPI.failure(capture) }
                value = try created.body.json
            } else {
                let (output, capture) = try await api.call { client in
                    try await client.createPlaylist(headers: .init(idempotencyKey: key), body: .json(body))
                }
                guard case .created(let created) = output else { throw NeptoneAPI.failure(capture) }
                value = try created.body.json
            }
            let playlist = CatalogMapping.playlist(value)
            return MutationReceipt(newRevision: playlist.revision, createdID: playlist.id, playlist: playlist)

        case .createBookmark:
            guard let data = request.bookmark else { throw RemoteAPIError.rejected(status: 400, code: "missing_bookmark_body") }
            let body = try JSONDecoder().decode(Schemas.BookmarkCreate.self, from: data)
            let value: Schemas.CreatedBookmark
            if request.durable {
                let (output, capture) = try await api.call { client in
                    try await client.createDurableBookmark(headers: .init(idempotencyKey: key), body: .json(body))
                }
                guard case .created(let created) = output else { throw NeptoneAPI.failure(capture) }
                value = try created.body.json
            } else {
                let (output, capture) = try await api.call { client in
                    try await client.createBookmark(headers: .init(idempotencyKey: key), body: .json(body))
                }
                guard case .created(let created) = output else { throw NeptoneAPI.failure(capture) }
                value = try created.body.json
            }
            switch value {
            case .BookBookmark(let mark): return MutationReceipt(createdID: mark.id)
            case .EpisodeBookmark(let mark): return MutationReceipt(createdID: mark.id)
            }
        default:
            throw RemoteAPIError.rejected(status: 400, code: "expected_creation")
        }
    }

    func send(_ mutation: OutboxMutation, idempotencyKey: UUID) async throws -> MutationReceipt {
        let key = idempotencyKey.uuidString.lowercased()
        switch mutation {
        case .setProgress(let ref, let position, let isFinished, let base):
            return try await sendProgress(ref, position: position, isFinished: isFinished, base: base, key: key)

        case .setFavorite(let ref, let isFavorite):
            return try await favourite(kind: CatalogMapping.favouriteKind(ref), id: ref.id, isFavorite, key: key)

        case .setCollectionFavorite(let collection, let id, let isFavorite):
            return try await favourite(kind: collection == .album ? .album : .artist, id: id, isFavorite, key: key)

        case .setRating(let target, let id, let stars):
            let kind: Components.Schemas.RatingKind = switch target {
            case .album: .album
            case .track: .musicTrack
            case .book: .book
            case .episode: .episode
            }
            let (output, capture) = try await api.call { client in
                try await client.putRating(path: .init(kind: kind, id: id), headers: .init(idempotencyKey: key), body: .json(.init(rating: stars)))
            }
            guard case .ok = output else { throw NeptoneAPI.failure(capture) }
            return MutationReceipt()

        case .createPlaylist, .createBookmark:
            let request = CreationRequest(id: idempotencyKey, durable: false, firstAttempt: clock(), bookmark: try await prepareBookmark(mutation))
            return try await sendCreation(mutation, request: request)

        case .renamePlaylist(let id, let name):
            let revision = try await playlistRevision(id)
            let (output, capture) = try await api.call { client in
                try await client.replacePlaylist(
                    path: .init(id: id), headers: .init(ifMatch: Self.etag(revision), idempotencyKey: key),
                    body: .json(.init(name: name, description: ""))
                )
            }
            guard case .ok(let ok) = output else { throw try await playlistFailure(capture, id: id) }
            return playlistReceipt(CatalogMapping.playlist(try ok.body.json), capture)

        case .deletePlaylist(let id):
            let revision = try await playlistRevision(id)
            let (output, capture) = try await api.call { client in
                try await client.deletePlaylist(path: .init(id: id), headers: .init(ifMatch: Self.etag(revision), idempotencyKey: key))
            }
            switch output {
            case .noContent: return MutationReceipt()
            case .notFound: return MutationReceipt() // already gone
            default: throw try await playlistFailure(capture, id: id)
            }

        case .addToPlaylist(let id, let trackID):
            let revision = try await playlistRevision(id)
            let (output, capture) = try await api.call { client in
                try await client.addPlaylistItems(
                    path: .init(id: id), headers: .init(ifMatch: Self.etag(revision), idempotencyKey: key),
                    body: .json(.init(trackIds: [trackID]))
                )
            }
            guard case .ok(let ok) = output else { throw try await playlistFailure(capture, id: id) }
            return playlistReceipt(CatalogMapping.playlist(try ok.body.json), capture)

        case .removeFromPlaylist(let id, let entryIDs):
            let revision = try await playlistRevision(id)
            let (output, capture) = try await api.call { client in
                try await client.removePlaylistItems(
                    path: .init(id: id), headers: .init(ifMatch: Self.etag(revision), idempotencyKey: key),
                    body: .json(.init(entryIds: entryIDs))
                )
            }
            guard case .ok(let ok) = output else { throw try await playlistFailure(capture, id: id) }
            return playlistReceipt(CatalogMapping.playlist(try ok.body.json), capture)

        case .reorderPlaylist(let id, let entryIDs):
            let revision = try await playlistRevision(id)
            let (output, capture) = try await api.call { client in
                try await client.reorderPlaylistItems(
                    path: .init(id: id), headers: .init(ifMatch: Self.etag(revision), idempotencyKey: key),
                    body: .json(.init(entryIds: entryIDs))
                )
            }
            guard case .ok(let ok) = output else { throw try await playlistFailure(capture, id: id) }
            return playlistReceipt(CatalogMapping.playlist(try ok.body.json), capture)

        case .movePlaylistEntry(let id, let entryID, let before, let after):
            let revision = try await playlistRevision(id)
            let (output, capture) = try await api.call { client in
                try await client.movePlaylistItem(
                    path: .init(id: id), headers: .init(ifMatch: Self.etag(revision), idempotencyKey: key),
                    body: .json(.init(entryId: entryID, before: before, after: after))
                )
            }
            guard case .ok(let ok) = output else { throw try await playlistFailure(capture, id: id) }
            return playlistReceipt(CatalogMapping.playlist(try ok.body.json), capture)

        case .setEpisodeState(let id, let read, let pinned, let completed):
            let (output, capture) = try await api.call { client in
                try await client.updateEpisodeState(
                    path: .init(id: id), headers: .init(idempotencyKey: key),
                    body: .json(.init(read: read, pin: pinned, completed: completed))
                )
            }
            guard case .noContent = output else { throw NeptoneAPI.failure(capture) }
            return MutationReceipt()

        case .setFollowing(let id, let isFollowing):
            if isFollowing {
                let (output, capture) = try await api.call { client in try await client.followShow(path: .init(id: id), headers: .init(idempotencyKey: key)) }
                guard case .noContent = output else { throw NeptoneAPI.failure(capture) }
                return MutationReceipt()
            } else {
                let (output, capture) = try await api.call { client in try await client.unfollowShow(path: .init(id: id), headers: .init(idempotencyKey: key)) }
                guard case .noContent = output else { throw NeptoneAPI.failure(capture) }
                return MutationReceipt()
            }

        case .replaceEpisodeQueue(let ids, let base):
            // The queue is one list per account: the listener's latest change on this device
            // wins. A stale revision (another device wrote since) is retried once against the
            // current revision, under a fresh key since the payload's precondition differs.
            return try await retryingStaleQueue(base: base, key: key, current: { try await episodeQueueRevision() }) { revision, key in
                let (output, capture) = try await api.call { client in
                    try await client.replaceEpisodeQueue(
                        headers: .init(ifMatch: revision.map(Self.etag), ifNoneMatch: revision == nil ? ._ast_ : nil, idempotencyKey: key),
                        body: .json(.init(episodeIds: ids))
                    )
                }
                guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
                return MutationReceipt(newRevision: Self.revision(fromETag: ok.headers.eTag))
            }

        case .replaceMusicQueue(let ids, let index, let positionMs, let base):
            return try await retryingStaleQueue(base: base, key: key, current: { try await musicQueueRevision() }) { revision, key in
                let (output, capture) = try await api.call { client in
                    try await client.replaceMusicQueue(
                        headers: .init(ifMatch: revision.map(Self.etag), ifNoneMatch: revision == nil ? ._ast_ : nil, idempotencyKey: key),
                        body: .json(.init(trackIds: ids, currentIndex: ids.isEmpty ? nil : index, positionMs: positionMs, shuffle: false, _repeat: .off))
                    )
                }
                guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
                return MutationReceipt(newRevision: Self.revision(fromETag: ok.headers.eTag))
            }

        case .deleteBookmark(let id):
            let (output, capture) = try await api.call { client in try await client.deleteBookmark(path: .init(id: id), headers: .init(idempotencyKey: key)) }
            switch output {
            case .noContent, .notFound: return MutationReceipt()
            default: throw NeptoneAPI.failure(capture)
            }

        case .reportPlay(let playID, let ref, let startedAt, let playedSeconds, let completed, let profile, let fromDownload):
            let kind: Schemas.PlayReport.KindPayload = switch ref.kind {
            case .music: .musicTrack
            case .podcasts: .episode
            case .audiobooks: .book
            }
            let report = Schemas.PlayReport(
                playId: playID.uuidString.lowercased(), kind: kind, itemId: ref.id,
                startedAt: Self.secondPrecision(startedAt), playedMs: CatalogMapping.milliseconds(playedSeconds),
                completed: completed, profile: Schemas.Profile(rawValue: profile) ?? .original,
                source: fromDownload ? .download : .stream
            )
            let (output, capture) = try await api.call { client in try await client.reportPlays(headers: .init(idempotencyKey: key), body: .json(.init(plays: [report]))) }
            guard case .ok = output else { throw NeptoneAPI.failure(capture) }
            return MutationReceipt()
        }
    }

    // MARK: Positions

    private func sendProgress(_ ref: MediaRef, position: TimeInterval, isFinished: Bool, base: Revision?, key: String) async throws -> MutationReceipt {
        let ifMatch = base.map(Self.etag)
        switch ref.kind {
        case .audiobooks:
            guard let book = await catalog.book(ref.id), let (track, offset) = book.trackPosition(at: position) else {
                throw RemoteAPIError.notFound
            }
            let update = Schemas.BookPositionUpdate(
                trackId: track.id, positionMs: CatalogMapping.milliseconds(offset), mediaRevision: track.audioVersion, completed: isFinished
            )
            let (output, capture) = try await api.call { client in
                try await client.putBookProgress(
                    path: .init(id: ref.id), headers: .init(ifMatch: ifMatch, ifNoneMatch: base == nil ? ._ast_ : nil, idempotencyKey: key), body: .json(update)
                )
            }
            switch output {
            case .ok(let ok):
                return MutationReceipt(newRevision: try ok.body.json.revision)
            default:
                if capture.status == 412 { throw try await currentProgress(ref, book: book) }
                throw NeptoneAPI.failure(capture)
            }

        case .podcasts:
            guard let edition = await catalog.episode(ref.id)?.editionID else { throw RemoteAPIError.notFound }
            let update = Schemas.EpisodePositionUpdate(editionId: edition, positionMs: CatalogMapping.milliseconds(position), completed: isFinished)
            let (output, capture) = try await api.call { client in
                try await client.putEpisodeProgress(
                    path: .init(id: ref.id),
                    headers: .init(ifMatch: ifMatch, ifNoneMatch: base == nil ? ._ast_ : nil, idempotencyKey: key),
                    body: .json(update)
                )
            }
            switch output {
            case .ok(let ok):
                return MutationReceipt(newRevision: try ok.body.json.revision)
            default:
                if capture.status == 412 { throw try await currentProgress(ref, book: nil) }
                throw NeptoneAPI.failure(capture)
            }

        case .music:
            // Music has no saved position, only the queue's.
            return MutationReceipt()
        }
    }

    /// After a 412: the server's record, shown to the listener next to this device's.
    private func currentProgress(_ ref: MediaRef, book: Book?) async throws -> RemoteAPIError {
        switch ref.kind {
        case .audiobooks:
            let (output, capture) = try await api.call { client in try await client.getBookProgress(path: .init(id: ref.id)) }
            guard case .ok(let ok) = output else { return NeptoneAPI.failure(capture) }
            let progress = CatalogMapping.bookProgress(try ok.body.json, book: book, bookID: ref.id, updatedAt: clock())
            return .preconditionFailed(ServerProgress(position: progress.position, isFinished: progress.isFinished, revision: progress.serverRevision ?? ""))
        case .podcasts:
            let (output, capture) = try await api.call { client in try await client.getEpisodeProgress(path: .init(id: ref.id)) }
            guard case .ok(let ok) = output else { return NeptoneAPI.failure(capture) }
            let progress = try ok.body.json
            return .preconditionFailed(ServerProgress(position: CatalogMapping.seconds(progress.positionMs), isFinished: progress.completed, revision: progress.revision))
        case .music:
            return .staleRevision(current: nil)
        }
    }

    // MARK: Helpers

    private func favourite(kind: Schemas.FavouriteKind, id: String, _ isFavorite: Bool, key: String) async throws -> MutationReceipt {
        if isFavorite {
            let (output, capture) = try await api.call { client in try await client.addFavourite(path: .init(kind: kind, id: id), headers: .init(idempotencyKey: key)) }
            guard case .noContent = output else { throw NeptoneAPI.failure(capture) }
            return MutationReceipt()
        } else {
            let (output, capture) = try await api.call { client in try await client.removeFavourite(path: .init(kind: kind, id: id), headers: .init(idempotencyKey: key)) }
            guard case .noContent = output else { throw NeptoneAPI.failure(capture) }
            return MutationReceipt()
        }
    }

    private func playlistRevision(_ id: Playlist.ID) async throws -> Revision {
        if let revision = await catalog.playlist(id)?.revision { return revision }
        guard let detail = try await playlistDetail(id) else { throw RemoteAPIError.notFound }
        return detail.revision
    }

    private func playlistReceipt(_ playlist: Playlist, _ capture: ResponseCapture) -> MutationReceipt {
        MutationReceipt(newRevision: playlist.revision, playlist: playlist)
    }

    /// A 412 on a playlist reports the server's current revision so the edit can be rebased.
    private func retryingStaleQueue(
        base: Revision?, key: String,
        current: () async throws -> Revision?,
        write: (Revision?, String) async throws -> MutationReceipt
    ) async throws -> MutationReceipt {
        do {
            return try await write(base, key)
        } catch RemoteAPIError.staleRevision {
            return try await write(try await current(), NeptoneAPI.newIdempotencyKey())
        }
    }

    private func episodeQueueRevision() async throws -> Revision? {
        let (output, capture) = try await api.call { client in try await client.getEpisodeQueue() }
        guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
        return ok.headers.eTag.map(Self.revision(fromETag:))
    }

    private func musicQueueRevision() async throws -> Revision? {
        let (output, capture) = try await api.call { client in try await client.getMusicQueue() }
        guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
        return ok.headers.eTag.map(Self.revision(fromETag:))
    }

    private func playlistFailure(_ capture: ResponseCapture, id: Playlist.ID) async throws -> RemoteAPIError {
        guard capture.status == 412 else { return NeptoneAPI.failure(capture) }
        let current = try? await playlistDetail(id)
        return .staleRevision(current: (current ?? nil)?.revision)
    }

    static func etag(_ revision: Revision) -> String { "\"\(revision)\"" }

    static func revision(fromETag etag: String) -> Revision {
        etag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// The contract's timestamps have second precision.
    static func secondPrecision(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
