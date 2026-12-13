import Foundation
import Testing
@testable import Neptone

/// Song favourites (the Favourites screen) and star ratings (Now Playing), against the fake
/// NeptoneD.
@Suite("Favourites and ratings")
@MainActor
struct FavouritesAndRatingsTests {
    let server = FakeNeptoneServer()
    let database = try! AppDatabase.inMemory()

    @Test func favouriteSongsAndRatingsSync() async throws {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), database: database))
        #expect(await dependencies.server?.refresh() == true)
        let session = ListeningSession(dependencies: dependencies, engine: SimulatedPlaybackEngine(autoTick: false))
        await session.libraryModel.start()
        let song = try #require(session.library.first { $0.kind == .music })

        session.libraryModel.toggleFavorite(song)
        session.libraryModel.setRating(song, stars: 4)
        #expect(session.libraryModel.isFavorite(song))
        #expect(session.libraryModel.rating(for: song) == 4)
        let catalog = LibraryCatalog(session: session, kind: .music)
        #expect(catalog.items(in: .favoriteSongs).map(\.id) == [song.id])
        #expect(catalog.links(in: .favorites).first?.route == .collection(.favoriteSongs))

        try await Task.sleep(for: .milliseconds(100))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.favouriteKeys().contains("music_track:\(song.id)"))
        #expect(await server.rating(kind: "music_track", id: song.id) == 4)
        #expect(try await dependencies.music.tracks().first { $0.id == song.id }?.rating == 4, "kept after the pull")

        session.libraryModel.setRating(song, stars: nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.rating(kind: "music_track", id: song.id) == nil)
    }
}
