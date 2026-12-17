import SwiftUI

/// Search on the server across the three kinds, grouped by kind with the tab's own kind
/// first, in the same rows the local search uses. Typing is debounced; when the server can't
/// be reached the results come from this iPhone's store and say so.
struct ServerSearchResults: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme
    @State private var results: Results?

    static let debounce: Duration = .milliseconds(300)

    let term: String
    let kind: MediaKind
    let service: CatalogService

    struct Results: Equatable {
        var term: String
        var sections: [Section]
        var isLocal: Bool
    }

    struct Section: Equatable, Identifiable {
        var kind: MediaKind
        var links: [LibraryLink]
        var items: [MediaItem]
        var id: MediaKind { kind }

        static func == (lhs: Section, rhs: Section) -> Bool {
            lhs.kind == rhs.kind && lhs.links.map(\.id) == rhs.links.map(\.id) && lhs.items == rhs.items
        }
    }

    private var podcastsOnly: Bool { kind == .podcasts }

    private func emptyMessage(for results: Results) -> String? {
        if results.isLocal {
            return "Not connected to your server. Nothing on this iPhone matches “\(results.term)”."
        }
        if podcastsOnly {
            return "Search covers your MediaVault catalog. Ask your server admin to add the RSS feed if the channel is missing."
        }
        return nil
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Group {
            if let results, results.term == term {
                if results.sections.isEmpty {
                    ListeningEmptyState(
                        "No results",
                        systemImage: "magnifyingglass",
                        message: emptyMessage(for: results)
                    )
                } else {
                    if results.isLocal {
                        Label("Not connected to your server. Showing what's on this iPhone.", systemImage: "wifi.slash")
                            .font(.footnote)
                            .foregroundStyle(theme.secondary)
                            .accessibilityIdentifier("search-local-notice")
                    }
                    ForEach(results.sections) { section in
                        VStack(alignment: .leading, spacing: 12) {
                            if !podcastsOnly {
                                SectionTitle(section.kind.title)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            if !section.links.isEmpty {
                                if podcastsOnly { SectionTitle("Channels").accessibilityAddTraits(.isHeader) }
                                LibraryLinkRows(links: section.links)
                            }
                            if !section.items.isEmpty {
                                if podcastsOnly { SectionTitle("Episodes").accessibilityAddTraits(.isHeader) }
                                let catalog = LibraryCatalog(session: session, kind: section.kind)
                                LibraryMediaRows(items: section.items, source: catalog.source(for:))
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("search-section-\(section.kind.rawValue)")
                    }
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .accessibilityLabel("Searching")
            }
        }
        .task(id: term) {
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            let result = await service.search(term, podcastsOnly: podcastsOnly)
            guard !Task.isCancelled else { return }
            results = Self.group(result, term: term, primary: kind, library: session.libraryModel)
        }
    }

    /// Groups hits by kind (primary first, then Music, Podcasts, Audiobooks). Playable hits
    /// become rows (the library's copy when there is one); albums, artists, shows and
    /// playlists become links.
    static func group(_ result: CatalogService.SearchResult, term: String, primary: MediaKind, library: LibraryModel) -> Results {
        var links: [MediaKind: [LibraryLink]] = [:]
        var items: [MediaKind: [MediaItem]] = [:]
        for hit in result.hits {
            switch hit {
            case .artist(let artist):
                links[.music, default: []].append(LibraryLink(title: artist.name, icon: "music.mic", route: .index(.artist(artist.name))))
            case .album(let album):
                links[.music, default: []].append(LibraryLink(title: album.title, subtitle: album.artistName, artwork: album.artwork, route: .collection(.album(artist: album.artistName, title: album.title))))
            case .playlist(let playlist):
                links[.music, default: []].append(LibraryLink(title: playlist.title, icon: "music.note.list", route: .collection(.playlist(playlist.id))))
            case .show(let show):
                links[.podcasts, default: []].append(LibraryLink(title: show.title, subtitle: show.author, artwork: show.artwork, route: .collection(.channel(show.title))))
            case .track(let track):
                items[.music, default: []].append(library.item(for: track.ref) ?? MediaItem(track))
            case .episode(let episode):
                items[.podcasts, default: []].append(library.item(for: episode.ref) ?? MediaItem(episode))
            case .book(let book):
                items[.audiobooks, default: []].append(library.item(for: book.ref) ?? MediaItem(book))
            }
        }
        let order = [primary] + MediaKind.allCases.filter { $0 != primary }
        let sections = order.compactMap { kind -> Section? in
            let kindLinks = Self.unique(links[kind] ?? [])
            var seen = Set<String>()
            let kindItems = (items[kind] ?? []).filter { seen.insert($0.id).inserted }
            guard !kindLinks.isEmpty || !kindItems.isEmpty else { return nil }
            return Section(kind: kind, links: kindLinks, items: kindItems)
        }
        return Results(term: term, sections: sections, isLocal: result.isLocal)
    }

    private static func unique(_ links: [LibraryLink]) -> [LibraryLink] {
        var seen = Set<LibraryRoute>()
        return links.filter { seen.insert($0.route).inserted }
    }
}
