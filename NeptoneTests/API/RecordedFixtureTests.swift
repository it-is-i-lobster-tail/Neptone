import Foundation
import Testing
@testable import Neptone

/// The generated client and the DTO mappers against responses recorded from a running
/// NeptoneD (`make dev FIXTURE_SET=synthetic`, captured with `neptone-player`).
struct RecordedFixtureTests {
    private static let catalogRoutes: [(String, Int, String)] = [
        ("GET v1/sync", 200, "sync-snapshot.json"),
        ("GET v1/me", 200, "me.json"),
        ("GET v1/me/continue", 200, "continue.json"),
        ("GET v1/books", 200, "books.json"),
        ("GET v1/books/*", 200, "book-detail.json"),
        ("GET v1/shows", 200, "shows.json"),
        ("GET v1/shows/*/episodes", 200, "show-episodes.json"),
        ("GET v1/me/playlists", 200, "playlists.json"),
        ("GET v1/me/playlists/*", 200, "playlist-created.json"),
        ("GET v1/me/favourites", 200, "favourites.json"),
        ("GET v1/me/home", 200, "home.json"),
        ("GET v1/search", 200, "search.json"),
    ]

    /// Values the server derives (ids, revisions) change with every recording; read them back
    /// from the fixture instead of pinning them.
    static func json(_ file: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: FixtureHTTP.data(file)) as? [String: Any])
    }

    static func syncTrack(titled title: String) throws -> [String: Any]? {
        let changes = try json("sync-snapshot.json")["changes"] as? [[String: Any]] ?? []
        return changes.lazy.compactMap { ($0["item"] as? [String: Any])?["track"] as? [String: Any] }.first { $0["title"] as? String == title }
    }

    private func remote(_ routes: [(String, Int, String)] = catalogRoutes, database: AppDatabase? = nil) throws -> LiveRemoteAPI {
        LiveRemoteAPI(http: FixtureHTTP(routes), catalog: StoreCatalogLookup(database: try database ?? AppDatabase.inMemory()))
    }

    @Test func meMapsGrantsFeaturesCertificateAndOfflinePolicy() async throws {
        let me = try await AccountAPI(http: FixtureHTTP(Self.catalogRoutes)).me()
        let account = me.account
        #expect(Set(account.grants) == [
            Grant(libraryID: "books-main", kind: .audiobooks), Grant(libraryID: "mixed", kind: .audiobooks),
            Grant(libraryID: "music-main", kind: .music), Grant(libraryID: "podcasts", kind: .podcasts),
        ])
        #expect(account.features?.isSuperset(of: ["audiobook", "podcast", "music"]) == true)
        #expect(account.maxOfflineDays == 30)
        #expect(account.certificateNotAfter == Date(timeIntervalSince1970: 1_797_760_406))
        #expect(account.certificateRenewAfter == Date(timeIntervalSince1970: 1_797_457_976))
        #expect(account.deviceID == (try Self.json("me.json")["device"] as? [String: Any])?["id"] as? String)
        #expect(account.deviceName == "test-a")
        #expect(account.lossyCodec == "opus-mp4")
        #expect(account.transcodingProfiles?[.music]?.contains(AudioProfile("160")) == true)
        #expect(account.transcodingProfiles?[.audiobooks]?.contains(AudioProfile("32")) == true)
        #expect(account.displayName == nil, "an empty display name means none")
        #expect(me.serverTime == FixtureHTTP.serverDate)
    }

    @Test func syncSnapshotMapsTheMusicCatalog() async throws {
        let page = try await remote().fetchChanges(since: nil, limit: 500)
        let tracks = page.upserts.compactMap { if case .track(let track) = $0 { track } else { nil } }
        let albums = page.upserts.compactMap { if case .album(let album) = $0 { album } else { nil } }
        let artists = page.upserts.compactMap { if case .artist(let artist) = $0 { artist } else { nil } }
        #expect(tracks.count == 14)
        #expect(albums.count == 6)
        #expect(artists.count == 7)
        #expect(page.isFullSnapshot)
        #expect(!page.hasMore)
        #expect(page.serverTime == FixtureHTTP.serverDate)
        #expect(!page.nextCursor.isEmpty)

        let single = try #require(tracks.first { $0.title == "Mixed Single" })
        let recorded = try #require(try Self.syncTrack(titled: "Mixed Single"))
        #expect(single.id == recorded["id"] as? String)
        #expect(single.artistName == "Synthetic Artist")
        #expect(single.albumID == (recorded["album"] as? [String: Any])?["id"] as? String)
        #expect(single.duration == 3)
        #expect(single.audioVersion == recorded["audio_version"] as? String)
        #expect(single.audioVersion.count == 64)
        let withArt = try #require(albums.first { $0.artwork != nil })
        #expect(withArt.artwork?.contentHash.hasPrefix("sha256:") == true)
    }

    @Test func syncFeedCarriesBooksShowsEpisodesAndPositions() async throws {
        let snapshot = try await remote().fetchChanges(since: nil, limit: 500)
        let books = snapshot.upserts.compactMap { if case .book(let book) = $0 { book } else { nil } }
        #expect(books.count == 3)
        let twoPart = try #require(books.first { $0.title == "Two Part Book" })
        #expect(twoPart.tracks.map(\.start) == [0, 3], "tracks with start_ms from the feed, no detail fetch")
        #expect(snapshot.upserts.contains { if case .show = $0 { true } else { false } })
        #expect(snapshot.upserts.count { if case .episode = $0 { true } else { false } } == 2)

        let incremental = try await remote([("GET v1/sync", 200, "sync-incremental.json")] + Self.catalogRoutes).fetchChanges(since: snapshot.nextCursor, limit: 500)
        let positions = incremental.upserts.compactMap { if case .progress(let value) = $0 { value } else { nil } }
        let bookPosition = try #require(positions.first { $0.ref == MediaRef(.audiobooks, twoPart.id) })
        #expect(bookPosition.position == 1.5)
        #expect(bookPosition.serverRevision == (try Self.json("book-progress.json"))["revision"] as? String)
        #expect(positions.contains { $0.ref.kind == .podcasts && $0.position == 1.2 })
    }

    @Test func listRoutesMapBooksEpisodesPlaylistsFavouritesAndPositions() async throws {
        let snapshot = try await remote().fetchAccountState()

        let books = try #require(snapshot.books)
        #expect(books.count == 3)
        let twoPart = try #require(books.first { $0.title == "Two Part Book" })
        let detail = try Self.json("book-detail.json")
        #expect(twoPart.tracks.map(\.id) == (detail["tracks"] as? [[String: Any]])?.compactMap { $0["id"] as? String })
        #expect(twoPart.tracks.map(\.start) == [0, 3], "track starts are cumulative")
        #expect(twoPart.duration == 6)
        #expect(twoPart.chapters.count == 2)
        #expect(twoPart.chapters.map(\.start) == [0, 3])
        #expect(twoPart.authors == ["Synthetic Author"])
        #expect(twoPart.narrators.isEmpty)

        let shows = try #require(snapshot.shows)
        #expect(shows.map(\.title) == ["Neptone Synthetic Podcast"])
        let episodes = try #require(snapshot.episodes)
        #expect(episodes.count == 2)
        let second = try #require(episodes.first { $0.title == "Synthetic episode 2" })
        #expect(second.showTitle == "Neptone Synthetic Podcast")
        #expect(second.editionID?.count == 32)
        #expect(second.isAvailable)
        #expect(second.isNew)
        #expect(second.publishedOrder > (episodes.first { $0.id != second.id }?.publishedOrder ?? .max))

        let playlists = try #require(snapshot.playlists)
        #expect(!playlists.isEmpty)
        #expect(playlists.allSatisfy { $0.revision?.count == 32 })
        let withEntries = try #require(playlists.first { !$0.trackIDs.isEmpty })
        #expect(withEntries.entryIDs.count == withEntries.trackIDs.count)

        let favourite = try #require((try Self.json("favourites.json")["favourites"] as? [[String: Any]])?.first?["id"] as? String)
        #expect(snapshot.favorites == [MediaRef(.music, favourite)])

        let bookProgress = try #require(snapshot.progress.first { $0.ref == MediaRef(.audiobooks, twoPart.id) })
        #expect(bookProgress.position == 1.5)
        #expect(bookProgress.serverRevision == (try Self.json("book-progress.json"))["revision"] as? String)
        #expect(snapshot.serverTime == FixtureHTTP.serverDate)
    }

    @Test func searchAndHomeDecode() async throws {
        let service = CatalogService(http: FixtureHTTP(Self.catalogRoutes), database: try AppDatabase.inMemory())
        let result = await service.search("Duet")
        #expect(!result.isLocal)
        #expect(result.hits.contains { if case .album(let album) = $0 { album.title == "Duet" } else { false } })
        #expect(result.hits.contains { $0.mediaKind == .music })
        let home = try #require(await service.home())
        #expect(home.continueListening.isEmpty)
    }

    @Test func recordedProblemsMapToClientErrors() throws {
        func problem(_ file: String, status: Int) throws -> RemoteAPIError {
            NeptoneAPI.error(for: APIProblem(status: status, body: try FixtureHTTP.data(file), headers: [:]))
        }
        #expect(try problem("problem-sync-cursor.json", status: 410) == .cursorExpired)
        #expect(try problem("problem-not-found.json", status: 404) == .notFound)
        #expect(try problem("problem-precondition.json", status: 412) == .staleRevision(current: nil))
        let parsed = APIProblem(status: 412, body: try FixtureHTTP.data("problem-precondition.json"), headers: [:])
        #expect(parsed.code == "stale_revision")
        #expect(parsed.requestID == (try Self.json("problem-precondition.json"))["request_id"] as? String)
        #expect(parsed.requestID?.count == 32)
    }

    @Test func cursorExpiryFromTheServerIsReported() async throws {
        let remote = try remote([("GET v1/sync", 410, "problem-sync-cursor.json")])
        await #expect(throws: RemoteAPIError.cursorExpired) {
            _ = try await remote.fetchChanges(since: "stale", limit: 100)
        }
    }
}
