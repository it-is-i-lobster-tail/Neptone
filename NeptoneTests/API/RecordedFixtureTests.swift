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
        #expect(account.deviceID == "52f029af270be29e694dc347d3e38dd0")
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

        let single = try #require(tracks.first { $0.id == "a1c0c7b100bde0a8a63c3de890d908f4" })
        #expect(single.title == "Mixed Single")
        #expect(single.artistName == "Synthetic Artist")
        #expect(single.albumID == "92407fa0b8015496693427fa96cd1f00")
        #expect(single.duration == 3)
        #expect(single.audioVersion == "73017f4d9179319078a2d5932562898a3a9359bc141474e3c78be28cf27d1f74")
        let withArt = try #require(albums.first { $0.artwork != nil })
        #expect(withArt.artwork?.contentHash.hasPrefix("sha256:") == true)
    }

    @Test func listRoutesMapBooksEpisodesPlaylistsFavouritesAndPositions() async throws {
        let snapshot = try await remote().fetchAccountState()

        let books = try #require(snapshot.books)
        #expect(books.count == 3)
        let twoPart = try #require(books.first { $0.id == "25462bb8c2f8cadcef7a650ff59d562c" })
        #expect(twoPart.tracks.map(\.id) == ["0af59d8092d4828e406191d8f9ac3dde", "4f81696b179197f84722d9e21ca23bd8"])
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
        let second = try #require(episodes.first { $0.id == "bd1ffd3cdeb17344da3bf5e45338958e" })
        #expect(second.showTitle == "Neptone Synthetic Podcast")
        #expect(second.editionID == "fafb810f63f08337f48966359ea1c31b")
        #expect(second.isAvailable)
        #expect(second.isNew)
        #expect(second.publishedOrder > (episodes.first { $0.id != second.id }?.publishedOrder ?? .max))

        let playlists = try #require(snapshot.playlists)
        #expect(!playlists.isEmpty)
        #expect(playlists.allSatisfy { $0.revision?.count == 32 })
        let withEntries = try #require(playlists.first { !$0.trackIDs.isEmpty })
        #expect(withEntries.entryIDs.count == withEntries.trackIDs.count)

        #expect(snapshot.favorites == [MediaRef(.music, "2006eed8a47d25d29573d748b1b0c965")])

        let bookProgress = try #require(snapshot.progress.first { $0.ref.kind == .audiobooks })
        #expect(bookProgress.ref.id == "25462bb8c2f8cadcef7a650ff59d562c")
        #expect(bookProgress.position == 1.5)
        #expect(bookProgress.serverRevision == "8ac0d7451e9ca0c683b0c5cf045456eb")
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
        #expect(parsed.requestID == "3f69cf08900eb23c985540d26a54aff2")
    }

    @Test func cursorExpiryFromTheServerIsReported() async throws {
        let remote = try remote([("GET v1/sync", 410, "problem-sync-cursor.json")])
        await #expect(throws: RemoteAPIError.cursorExpired) {
            _ = try await remote.fetchChanges(since: "stale", limit: 100)
        }
    }
}
