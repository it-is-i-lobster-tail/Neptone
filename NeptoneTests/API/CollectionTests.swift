import Foundation
import Testing
@testable import Neptone

/// Albums and playlists as the server's `album` / `playlist` downloads, and favourite albums
/// and artists.
@Suite("Albums, playlists and favourites")
@MainActor
struct CollectionTests {
    let server = FakeNeptoneServer()
    let trackRefs = FakeNeptoneServer.trackIDs.map { MediaRef(.music, $0) }

    private func connect() async throws -> (AppDependencies, LibraryModel, DownloadManager) {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi)))
        #expect(await dependencies.server?.refresh() == true)
        let library = LibraryModel(dependencies: dependencies)
        await library.start()
        let downloads = try #require(dependencies.downloads as? DownloadManager)
        return (dependencies, library, downloads)
    }

    private func requests(_ library: LibraryModel, _ ids: [String], group: DownloadGroup) -> [DownloadRequest] {
        ids.compactMap { id in library.items.first { $0.id == id } }.map { DownloadsModel.request(for: $0, group: group) }
    }

    @Test(arguments: ["", "  "])
    func missingAuthorHasAReadableLabelAndKeepsItsOwnRoute(_ missing: String) throws {
        var untagged = Fixtures.book("missing")
        untagged.authors = missing.isEmpty ? [] : [missing]
        var named = Fixtures.book("named")
        named.authors = ["Unknown Author"]
        let catalog = LibraryCatalog(items: [MediaItem(untagged), MediaItem(named)], playlists: [], recentChannels: [])
        let index = LibraryIndex.author(missing)
        let link = try #require(catalog.authors.first { $0.route == .index(index) })
        #expect(link.title == "Unknown Author")
        #expect(index.title == link.title)
        #expect(catalog.items(in: index).map(\.id) == ["missing"])
        #expect(catalog.items(in: .author("Unknown Author")).map(\.id) == ["named"])
    }

    @Test func anAlbumIsOneServerDownloadWithAVisibleRecordPerTrack() async throws {
        let (_, library, downloads) = try await connect()
        let album = DownloadGroup(kind: .album, id: FakeNeptoneServer.albumID)

        await downloads.enqueue(requests(library, FakeNeptoneServer.trackIDs, group: album))

        #expect(await waitFor { let all = await downloads.downloads(); return all.count == 3 && all.allSatisfy { $0.state == .completed } })
        let records = await downloads.downloads()
        #expect(Set(records.map(\.ref)) == Set(trackRefs), "each track keeps its own record and progress")
        #expect(records.allSatisfy { $0.group == album })
        #expect(await server.downloadRequests() == ["album:\(FakeNeptoneServer.albumID)"])
        #expect(await waitFor { await server.confirmedFiles() == Set(FakeNeptoneServer.trackIDs) })
    }

    @Test func removeAllErasesAnAlbumAndReleasesItOnTheServer() async throws {
        let (dependencies, library, downloads) = try await connect()
        let album = DownloadGroup(kind: .album, id: FakeNeptoneServer.albumID)
        await downloads.enqueue(requests(library, FakeNeptoneServer.trackIDs, group: album))
        #expect(await waitFor { let all = await downloads.downloads(); return all.count == 3 && all.allSatisfy { $0.state == .completed } })
        #expect(await waitFor { await server.confirmedFiles() == Set(FakeNeptoneServer.trackIDs) })

        await downloads.removeAll()
        #expect(await downloads.downloads().isEmpty)
        #expect(await waitFor { await server.downloadCount() == 0 }, "DELETE /me/downloads/{id} for the album")
        // Nothing comes back: a later sync, settings change or relaunch keeps it empty.
        #expect(await dependencies.server?.refresh() == true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await downloads.downloads().isEmpty)
        let files = (try? FileManager.default.contentsOfDirectory(at: await downloads.directory, includingPropertiesForKeys: nil)) ?? []
        #expect(files.filter { !$0.lastPathComponent.hasPrefix(".") }.isEmpty, "\(files)")
    }

    @Test func aChangedPlaylistIsRequestedAgainAsANewSnapshot() async throws {
        let playlistID = await server.createPlaylist(name: "Road", trackIDs: Array(FakeNeptoneServer.trackIDs.prefix(2)))
        let (dependencies, library, downloads) = try await connect()
        let playlist = try #require(library.playlists.first { $0.id == playlistID })
        let group = DownloadGroup(kind: .playlist, id: playlistID, revision: playlist.revision)
        await downloads.enqueue(requests(library, playlist.items.map(\.id), group: group))
        #expect(await waitFor { let all = await downloads.downloads(); return all.count == 2 && all.allSatisfy { $0.state == .completed } })
        #expect(await server.downloadRequests() == ["playlist:\(playlistID)"])

        // Another device swaps the first track for the third.
        await server.setPlaylistTracks(playlistID, [FakeNeptoneServer.trackIDs[1], FakeNeptoneServer.trackIDs[2]])
        #expect(await dependencies.server?.refresh() == true)

        #expect(await waitFor {
            let refs = Set(await downloads.downloads().map(\.ref))
            return refs == [trackRefs[1], trackRefs[2]]
        }, "the track that left is removed and the new one fetched")
        #expect(await waitFor { await downloads.downloads().allSatisfy { $0.state == .completed } })
        let revision = try #require(try await dependencies.music.playlists().first { $0.id == playlistID }?.revision)
        #expect(revision != playlist.revision)
        #expect(await downloads.downloads().allSatisfy { $0.group?.revision == revision })
        #expect(await waitFor { await server.downloadRequests() == ["playlist:\(playlistID)"] }, "the old snapshot was deleted")
        #expect(await waitFor { await server.confirmedFiles() == [FakeNeptoneServer.trackIDs[1], FakeNeptoneServer.trackIDs[2]] },
                "the kept track is confirmed into the new snapshot without fetching it again")
    }

    @Test func favouriteAlbumsAndArtistsAreKeptLocallyAndSynced() async throws {
        await server.addFavourite(kind: "artist", id: FakeNeptoneServer.artistID)
        let (dependencies, library, _) = try await connect()
        let artist = CollectionFavorite(collection: .artist, id: FakeNeptoneServer.artistID)
        let album = CollectionFavorite(collection: .album, id: FakeNeptoneServer.albumID)
        #expect(library.isFavorite(artist), "a favourite from another device arrives")
        #expect(!library.isFavorite(album))

        library.toggleFavorite(album)
        #expect(library.isFavorite(album))
        #expect(await waitFor { (try? await dependencies.listening.collectionFavorites()) == [artist, album] })
        #expect(await dependencies.server?.refresh() == true)
        #expect(await server.favouriteRefs().contains("album:\(FakeNeptoneServer.albumID)"))

        library.toggleFavorite(artist)
        #expect(await waitFor { (try? await dependencies.listening.collectionFavorites()) == [album] })
        #expect(await dependencies.server?.refresh() == true)
        #expect(await !server.favouriteRefs().contains("artist:\(FakeNeptoneServer.artistID)"))
        #expect(await waitFor { await MainActor.run { library.collectionFavorites == [album] } })

        let catalog = LibraryCatalog(items: library.items.filter { $0.kind == .music }, playlists: [], recentChannels: [], favorites: library.collectionFavorites)
        #expect(catalog.musicLinks.contains { $0.title == "Favourites" && $0.count == 1 })
        #expect(catalog.favoriteLinks.map(\.title) == ["Fake Album"])
    }

    private func waitFor(timeout: Duration = .seconds(10), _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}
