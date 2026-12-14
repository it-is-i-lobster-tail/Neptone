import Foundation
import Testing
@testable import Neptone

/// A newer NeptoneD may add enum values and item kinds. Each `unknown-*.json` fixture
/// (`API/make-unknown-fixtures.py`) puts a value no server sends today into every enum the app
/// reads; the response must still decode and the known parts must still map.
struct UnknownValueTests {
    private static let future = "from_the_future"

    private func decode<T: Decodable>(_ type: T.Type, _ file: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: FixtureHTTP.data(file))
    }

    /// Downloads have no offline limit: `offline_policy` and `offline_until` are never read, and
    /// a NeptoneD that still sends them or has stopped sending them both decode.
    @Test func offlineLimitFieldsAreOptional() throws {
        func stripped(_ file: String, _ key: String) throws -> Data {
            var object = try #require(try JSONSerialization.jsonObject(with: FixtureHTTP.data(file)) as? [String: Any])
            #expect(object[key] != nil, "\(file) still carries \(key)")
            object[key] = nil
            return try JSONSerialization.data(withJSONObject: object)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        _ = try decode(Schemas.Me.self, "me.json")
        let me = try decoder.decode(Schemas.Me.self, from: try stripped("me.json", "offline_policy"))
        #expect(me.offlinePolicy == nil)
        _ = try decode(Schemas.Download.self, "download-ready.json")
        _ = try decoder.decode(Schemas.Download.self, from: try stripped("download-ready.json", "offline_until"))
        let account = AccountAPI.account(try decoder.decode(Schemas.Me.self, from: try stripped("me.json", "offline_policy")))
        #expect(!account.grants.isEmpty)
    }

    @Test func everyConsumedSchemaDecodesWithUnknownValues() throws {
        let me = try decode(Schemas.Me.self, "unknown-me.json")
        #expect(me.role.rawValue == Self.future)
        #expect(me.device.source.rawValue == Self.future)
        #expect(me.grants.flatMap(\.mediaKinds).contains(.init(rawValue: Self.future)!))

        let sync = try decode(Schemas.SyncPage.self, "unknown-sync.json")
        #expect(sync.changes.contains { $0.kind.rawValue == Self.future })
        #expect(sync.changes.contains { $0.op.rawValue == Self.future })
        #expect(sync.changes.contains { if case ._unknown(Self.future) = $0.item { true } else { false } })

        let search = try decode(Schemas.SearchResults.self, "unknown-search.json")
        #expect(search.results.contains { if case ._unknown(Self.future) = $0 { true } else { false } })

        _ = try decode(Schemas.Home.self, "unknown-home.json")

        let favourites = try decode(Schemas.FavouritesPage.self, "unknown-favourites.json")
        #expect(favourites.favourites.contains { $0.kind.rawValue == Self.future })

        let download = try decode(Schemas.Download.self, "unknown-download.json")
        #expect(download.kind.rawValue == Self.future)
        #expect(download.profile.rawValue == Self.future)
        #expect(download.files.contains { $0.state.rawValue == Self.future })

        let representations = try decode(Schemas.TrackRepresentations.self, "unknown-representations.json")
        #expect(representations.representations.contains { $0.profile.rawValue == Self.future })
    }

    @Test func unknownValuesRoundTripVerbatim() throws {
        let value = Schemas.DownloadKind(rawValue: "video")
        #expect(value == ._unknown("video"))
        #expect(value?.rawValue == "video")
        let encoded = try JSONEncoder().encode([value])
        #expect(String(decoding: encoded, as: UTF8.self) == #"["video"]"#)
        #expect(Schemas.DownloadKind(rawValue: "album") == .album)
        #expect(!Schemas.DownloadKind.allCases.contains(._unknown("video")), "allCases lists known values only")
    }

    @Test func mappersSkipWhatTheyDontKnow() async throws {
        let routes: [(String, Int, String)] = [
            ("GET v1/me", 200, "unknown-me.json"),
            ("GET v1/sync", 200, "unknown-sync.json"),
            ("GET v1/search", 200, "unknown-search.json"),
            ("GET v1/me/home", 200, "unknown-home.json"),
        ]
        let http = FixtureHTTP(routes)
        let account = try await AccountAPI(http: http).me().account
        #expect(Set(account.grants.map(\.kind)) == [.audiobooks, .music, .podcasts], "the unknown media kind is dropped")

        let database = try AppDatabase.inMemory()
        let page = try await LiveRemoteAPI(http: http, catalog: StoreCatalogLookup(database: database)).fetchChanges(since: nil, limit: 500)
        let tracks = page.upserts.compactMap { if case .track(let track) = $0 { track } else { nil } }
        #expect(tracks.count == 14, "known items map; the unknown kind and op are skipped")
        #expect(!page.deletions.contains { $0.id == "v2" })

        let catalog = CatalogService(http: http, database: database)
        let result = await catalog.search("Duet")
        #expect(!result.hits.isEmpty)
        #expect(!result.isLocal)
        let home = await catalog.home()
        #expect(home != nil)
    }
}
