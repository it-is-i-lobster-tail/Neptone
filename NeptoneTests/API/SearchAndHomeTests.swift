import Foundation
import Testing
@testable import Neptone

/// The library screens' server search and home sections.
@Suite("Server search and home")
@MainActor
struct SearchAndHomeTests {
    let server = FakeNeptoneServer()

    private func connect() async throws -> (AppDependencies, LibraryModel, CatalogService) {
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi)))
        let ok = await dependencies.server?.refresh()
        let failure = await dependencies.server?.lastError
        #expect(ok == true, "\(String(describing: failure))")
        let library = LibraryModel(dependencies: dependencies)
        await library.start()
        return (dependencies, library, try #require(dependencies.catalogService))
    }

    @Test func resultsAreGroupedByKindWithTheTabsKindFirst() async throws {
        let (_, library, service) = try await connect()
        let result = await service.search("Fake")
        #expect(!result.isLocal)

        let grouped = ServerSearchResults.group(result, term: "Fake", primary: .audiobooks, library: library)
        #expect(grouped.sections.first?.kind == .audiobooks)
        #expect(grouped.sections.map(\.kind) == grouped.sections.map(\.kind).sorted { lhs, rhs in
            lhs == .audiobooks || (rhs != .audiobooks && MediaKind.allCases.firstIndex(of: lhs)! < MediaKind.allCases.firstIndex(of: rhs)!)
        })
        let books = try #require(grouped.sections.first { $0.kind == .audiobooks })
        #expect(books.items.contains { $0.id == FakeNeptoneServer.bookID && $0.tracks.count == 1 }, "the library's copy, with its tracks")
        for section in grouped.sections {
            #expect(section.items.allSatisfy { $0.kind == section.kind }, "a result never appears under another kind")
        }
        let music = try #require(grouped.sections.first { $0.kind == .music })
        #expect(music.links.contains { $0.route == .collection(.album(artist: "Fake Artist", title: "Fake Album")) })
        #expect(music.links.contains { $0.route == .index(.artist("Fake Artist")) })
    }

    @Test func offlineSearchFallsBackToThisDevice() async throws {
        let (_, library, service) = try await connect()
        await server.set(unreachable: true)

        let result = await service.search("Tone")
        #expect(result.isLocal)
        let grouped = ServerSearchResults.group(result, term: "Tone", primary: .music, library: library)
        let music = try #require(grouped.sections.first)
        #expect(music.kind == .music)
        #expect(Set(music.items.map(\.title)) == ["Opening Tone", "Second Tone", "Closing Tone"])
    }

    @Test func homeComesFromTheServerAndIsCachedForOfflineLaunches() async throws {
        await server.setBookProgress(FakeNeptoneServer.longBookID, trackID: FakeNeptoneServer.id(0xD5), positionMs: 5_000)
        let (dependencies, library, _) = try await connect()
        await library.refreshHome(force: true)
        let home = try #require(library.home)
        #expect(library.homeItems(home.recentlyAdded, kind: .music).map(\.id) == FakeNeptoneServer.trackIDs)
        #expect(library.homeItems(home.continueListening.map(\.ref), kind: .audiobooks).map(\.id) == [FakeNeptoneServer.longBookID])

        // A later launch without the server paints the cached home straight away.
        await server.set(unreachable: true)
        let offline = LibraryModel(dependencies: dependencies)
        await offline.start()
        #expect(offline.home == home)
        await offline.refreshHome(force: true)
        #expect(offline.home == home, "a failed refresh keeps the cache")
    }
}
