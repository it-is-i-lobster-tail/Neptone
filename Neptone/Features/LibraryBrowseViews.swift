import SwiftUI

struct LibraryScroll<Content: View>: View {
    var compact = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: compact ? 12 : 22, content: content)
                .padding(.horizontal, 18)
                .padding(.top, compact ? 8 : 14)
                .padding(.bottom, 24)
                .frame(maxWidth: 650)
                .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

struct LibraryBrowsePage<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""

    let title: String
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        VStack(spacing: 0) {
            PinnedSearchBar(prompt: "Search \(title)", query: $query)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .frame(maxWidth: 650)
                .frame(maxWidth: .infinity)
                .background(theme.background)

            LibraryScroll {
                content(query.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        .background(theme.background.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
    }
}

struct LibraryIndexScreen: View {
    @Environment(ListeningSession.self) private var session
    @State private var isSeriesExpanded = true
    @State private var isStandaloneExpanded = true

    let index: LibraryIndex
    let kind: MediaKind

    var body: some View {
        let catalog = LibraryCatalog(session: session, kind: kind)

        LibraryBrowsePage(title: index.title) { term in
            if term.isEmpty {
                let links = catalog.links(in: index)

                if links.isEmpty {
                    ListeningEmptyState("Nothing here yet", systemImage: "tray")
                } else {
                    switch index {
                    case .albums, .artist:
                        LibraryGrid(links: links)
                    case .artists, .playlists:
                        LibraryLinkRows(links: links)
                    case .author:
                        authorGroups(links)
                    }
                }
            } else {
                LibrarySearchResults(
                    items: catalog.items(in: index),
                    links: catalog.searchLinks(in: index),
                    term: term,
                    source: catalog.source(for:)
                )
            }
        }
    }

    @ViewBuilder
    private func authorGroups(_ links: [LibraryLink]) -> some View {
        let series = links.filter { link in
            if case .collection(.series) = link.route { return true }
            return false
        }
        let standalone = links.filter { link in
            if case .item = link.route { return true }
            return false
        }

        if !series.isEmpty {
            AuthorBookGroup(title: "Series", links: series, isExpanded: $isSeriesExpanded)
        }
        if !standalone.isEmpty {
            AuthorBookGroup(title: "Standalone Books", links: standalone, isExpanded: $isStandaloneExpanded)
        }
    }
}

private struct AuthorBookGroup: View {
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let links: [LibraryLink]
    @Binding var isExpanded: Bool

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        VStack(alignment: .leading, spacing: 8) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 12) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(theme.foreground)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.accent)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(theme.accent.opacity(0.08), in: .rect(cornerRadius: 14))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
                LibraryLinkRows(links: links)
            }
        }
    }
}

struct LibraryCollectionScreen: View {
    @Environment(ListeningSession.self) private var session

    let collection: LibraryCollection
    let kind: MediaKind

    var body: some View {
        let catalog = LibraryCatalog(session: session, kind: kind)
        let title = catalog.title(of: collection)
        let items = catalog.items(in: collection)

        LibraryBrowsePage(title: title) { term in
            if !term.isEmpty {
                LibrarySearchResults(items: items, term: term, source: { _ in collection })
            } else if let first = items.first {
                if let summary = collectionSummary(count: items.count) {
                    LibraryCollectionHeader(
                        title: title,
                        summary: summary,
                        creatorItem: showsCreator ? first : nil,
                        artwork: collection == .upNext ? nil : first.artwork,
                        symbol: collection.previewSymbol,
                        play: canPlayCollection ? {
                            session.play(first, queue: collection.upcomingItems(after: first, in: items))
                        } : nil
                    )
                }
                LibraryMediaRows(items: items, source: { _ in collection })
            } else {
                ListeningEmptyState("Nothing here yet", systemImage: "tray")
            }
        }
    }

    private var canPlayCollection: Bool {
        switch collection {
        case .album, .playlist, .channel, .upNext: true
        default: false
        }
    }

    private var showsCreator: Bool {
        switch collection {
        case .album, .series: true
        default: false
        }
    }

    private func collectionSummary(count: Int) -> String? {
        switch collection {
        case .album, .playlist:
            countLabel(count, singular: "song")
        case .channel, .upNext:
            countLabel(count, singular: "episode")
        case .series:
            countLabel(count, singular: "book")
        case .songs, .single:
            nil
        }
    }
}

private struct LibraryCollectionHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    let summary: String
    let creatorItem: MediaItem?
    let artwork: ArtworkRef?
    let symbol: String
    let play: (() -> Void)?

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 14))

        layout {
            if let artwork {
                MediaCover(artwork: artwork, radius: 12)
                    .frame(width: 86, height: 86)
            } else {
                Image(systemName: symbol)
                    .font(.largeTitle.weight(.medium))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(theme.accent)
                    .frame(width: 86, height: 86)
                    .background(theme.accent.opacity(0.09), in: .rect(cornerRadius: 12))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(.title2, design: .serif, weight: .bold))
                    .foregroundStyle(theme.foreground)
                    .accessibilityAddTraits(.isHeader)
                if let creatorItem {
                    MediaBylineLink(creatorFor: creatorItem)
                        .font(.subheadline)
                }
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(theme.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)

            if let play {
                Button(action: play) {
                    Image(systemName: "play.fill")
                        .font(.body.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(theme.onAccent)
                        .frame(width: 44, height: 44)
                        .background(theme.accent, in: .circle)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play \(title)")
            }
        }
        .padding(12)
        .listeningSurface(radius: 17, theme: theme)
    }
}

struct LibraryPreviewSection: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    let items: [MediaItem]
    let source: LibraryCollection
    var emptyMessage: String = "New items will appear here."
    var compact = false

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let headingLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 12))

        VStack(alignment: .leading, spacing: compact ? 4 : 8) {
            headingLayout {
                HStack(spacing: 8) {
                    Image(systemName: source.previewSymbol)
                        .font(.body.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(theme.accent)
                        .accessibilityHidden(true)
                    SectionTitle(title)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !items.isEmpty {
                    NavigationLink(value: LibraryRoute.collection(source)) {
                        Text("See All")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.accent)
                            .multilineTextAlignment(.trailing)
                            .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 5)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("See all \(title)")
                }
            }

            if items.isEmpty {
                ListeningEmptyState("Nothing here yet", systemImage: "tray", message: emptyMessage)
            } else {
                LibraryMediaRows(items: Array(items.prefix(5)), source: { _ in source }, compact: compact)
            }
        }
    }
}

struct LibrarySearchResults: View {
    let items: [MediaItem]
    var links: [LibraryLink] = []
    let term: String
    let source: (MediaItem) -> LibraryCollection
    var currentItem: MediaItem?
    var clearQuery: (() -> Void)?

    var body: some View {
        let matchingLinks = links.filter { link in
            link.title.localizedStandardContains(term)
                || link.subtitle?.localizedStandardContains(term) == true
        }
        let matchingItems = items.filter { $0.matchesLibrarySearch(term) }

        if matchingLinks.isEmpty && matchingItems.isEmpty {
            ListeningEmptyState(
                "No matches found",
                systemImage: "magnifyingglass",
                message: "Try another title, creator, or chapter."
            )
        } else {
            if !matchingLinks.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle("Collections")
                    LibraryLinkRows(links: matchingLinks)
                }
            }

            if !matchingItems.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle(matchingLinks.isEmpty ? "Results" : "Titles")
                    LibraryMediaRows(
                        items: matchingItems,
                        source: source,
                        searchTerm: term,
                        currentItem: currentItem,
                        clearQuery: clearQuery
                    )
                }
            }
        }
    }
}

struct LibraryGrid: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let links: [LibraryLink]

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let columns: [GridItem] = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 136, maximum: 216), spacing: 12, alignment: .top)]

        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            ForEach(links) { link in
                NavigationLink(value: link.route) {
                    VStack(alignment: .leading, spacing: 7) {
                        if let artwork = link.artwork {
                            MediaCover(artwork: artwork, radius: 10)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(link.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            if let subtitle = link.subtitle {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(theme.secondary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(8)
                    .contentShape(.rect)
                    .listeningSurface(radius: 15, theme: theme)
                    .accessibilityElement(children: .combine)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct LibraryLinkRows: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let links: [LibraryLink]
    var compact = false

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        LibraryGroupedRows(links, dividerInset: 14) { link in
            NavigationLink(value: link.route) {
                HStack(spacing: 12) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        if let artwork = link.artwork {
                            MediaCover(artwork: artwork, radius: 7)
                                .frame(width: 35, height: 35)
                        } else if let icon = link.icon {
                            Image(systemName: icon)
                                .font(.body.weight(.medium))
                                .foregroundStyle(theme.accent)
                                .frame(width: 24)
                                .accessibilityHidden(true)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(link.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(theme.foreground)
                        if let subtitle = link.subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(theme.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if !dynamicTypeSize.isAccessibilitySize {
                        if let count = link.count {
                            Text(count, format: .number)
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(theme.secondary)
                        }
                        LibraryChevron()
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .frame(minHeight: compact ? 44 : 49)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
        }
    }
}

struct LibraryMediaRows: View {
    @Environment(ListeningSession.self) private var session

    let items: [MediaItem]
    let source: (MediaItem) -> LibraryCollection
    var searchTerm: String?
    var currentItem: MediaItem?
    var clearQuery: (() -> Void)?
    var compact = false

    var body: some View {
        LibraryGroupedRows(items, dividerInset: 10) { item in
            let collection = source(item)
            if item.kind == .music {
                SongButton(item: item) {
                    LibraryCatalog(session: session, kind: .music).items(in: collection)
                } label: { isPlaying in
                    mediaLabel(for: item, in: collection, isPlaying: isPlaying)
                }
            } else if item.id == currentItem?.id, let clearQuery {
                Button(action: clearQuery) { mediaLabel(for: item, in: collection) }
                    .buttonStyle(.plain)
            } else {
                NavigationLink(value: LibraryRoute.item(item.id, collection)) {
                    mediaLabel(for: item, in: collection)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func mediaLabel(
        for item: MediaItem,
        in collection: LibraryCollection,
        isPlaying: Bool = false
    ) -> some View {
        LibraryMediaLabel(
            item: item,
            collection: collection,
            context: searchTerm.flatMap { item.matchingChapter(inLibrarySearch: $0) },
            usesCollectionSubtitle: searchTerm == nil,
            compact: compact,
            isPlaying: isPlaying
        )
    }
}

private struct LibraryGroupedRows<Item: Identifiable, Row: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    let items: [Item]
    let dividerInset: CGFloat
    @ViewBuilder let row: (Item) -> Row

    init(_ items: [Item], dividerInset: CGFloat, @ViewBuilder row: @escaping (Item) -> Row) {
        self.items = items
        self.dividerInset = dividerInset
        self.row = row
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        LazyVStack(spacing: 0) {
            ForEach(items) { item in
                row(item)
                    .overlay(alignment: .bottom) {
                        if item.id != items.last?.id {
                            Rectangle()
                                .fill(theme.border)
                                .frame(height: 1)
                                .padding(.horizontal, dividerInset)
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
        .listeningSurface(radius: 16, theme: theme)
    }
}

private struct LibraryMediaLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: MediaItem
    let collection: LibraryCollection
    let context: String?
    let usesCollectionSubtitle: Bool
    let compact: Bool
    let isPlaying: Bool

    private var subtitle: String {
        guard usesCollectionSubtitle else { return item.subtitle }

        return switch collection {
        case .album where item.number > 0: "Track \(item.number)"
        case .channel where item.number > 0: "Episode \(item.number)"
        case .series where item.number > 0: "Book \(item.number) · \(item.subtitle)"
        default: item.subtitle
        }
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
            : AnyLayout(HStackLayout(spacing: 10))

        layout {
            MediaCover(artwork: item.artwork, radius: 7)
                .frame(width: compact ? 41 : 44, height: compact ? 41 : 44)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if isPlaying {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.accent)
                            .accessibilityHidden(true)
                    }
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.foreground)
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(theme.secondary)
                    .lineLimit(compact ? 1 : nil)
                if let context {
                    Text(context)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.accent)
                }
                if item.kind == .audiobooks {
                    LibraryBookProgress(item: item)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)

            if !dynamicTypeSize.isAccessibilitySize {
                if item.kind != .audiobooks {
                    Text(formatTime(item.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(theme.secondary)
                }
                if item.kind != .music {
                    LibraryChevron()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, compact ? 6 : 7)
        .padding(.leading, 9)
        .padding(.trailing, 12)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

private struct LibraryBookProgress: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme

    let item: MediaItem

    var body: some View {
        let position = session.position(for: item)

        if position > 0 && position < item.duration {
            let theme = NeptoneTheme(colorScheme)
            let remaining = Duration.seconds((item.duration - position).rounded(.up))
                .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))

            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: session.progress(for: item))
                    .tint(theme.accent)
                    .frame(maxWidth: 100)
                    .accessibilityLabel("Listening progress")
                Text("\(remaining) left")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(theme.accent)
            }
            .padding(.top, 3)
        }
    }
}

private struct LibraryChevron: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(NeptoneTheme(colorScheme).icon)
            .accessibilityHidden(true)
    }
}
