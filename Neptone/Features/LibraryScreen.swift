import SwiftUI

struct LibraryScreen: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.dependencies) private var dependencies
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(PublicPodcast.followsKey) private var savedPodcastFollows = Data()
    @AppStorage(PublicPodcastLibraryEpisode.savedKey) private var savedPodcastEpisodes = Data()
    @State private var podcastDownloads = DownloadsModel()
    @State private var query = ""
    @State private var isNarrow = false
    @State private var sync = SyncModel()

    let kind: MediaKind

    private var compactMusicLayout: Bool { kind == .music && isNarrow && dynamicTypeSize <= .large }

    var body: some View {
        let catalog = LibraryCatalog(session: session, kind: kind)
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(spacing: 0) {
            TabHeader(
                title: kind.title,
                query: $query,
                showsNeptune: true,
                searchPrompt: kind == .podcasts ? "Search podcasts" : nil
            )

            LibraryScroll(compact: compactMusicLayout) {
                SyncStatusBanner(model: sync)
                if kind == .podcasts, !term.isEmpty {
                    PodcastSearchResults(term: term, followed: PublicPodcast.follows(in: savedPodcastFollows))
                } else if kind == .podcasts || !catalog.items.isEmpty {
                    if term.isEmpty {
                        libraryContent(catalog)
                    } else if let service = dependencies.catalogService {
                        ServerSearchResults(term: term, kind: kind, service: service)
                    } else {
                        LibrarySearchResults(
                            items: catalog.items,
                            links: catalog.searchLinks(for: kind),
                            term: term,
                            source: catalog.source(for:)
                        )
                    }
                } else {
                    if session.hasLoadedLibrary {
                        LibraryEmptyState(kind: kind)
                    }
                }
            }
        }
        .background(NeptoneTheme(colorScheme).background.ignoresSafeArea())
        .navigationTitle(kind.title)
        .toolbarVisibility(.hidden, for: .navigationBar)
        .task {
            if kind == .podcasts { await podcastDownloads.bind(dependencies.downloads) }
            if dependencies.syncIssues != nil { await sync.bind(dependencies) }
        }
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width <= 380
        } action: { isNarrow = $0 }
    }

    /// The server's home, per kind: what's in progress and what's new.
    @ViewBuilder
    private func homeSections(_ catalog: LibraryCatalog) -> some View {
        let continuing = catalog.continueListening.filter { $0.id != session.audiobookToResume?.id }
        if !continuing.isEmpty {
            LibraryPreviewSection(title: "Continue Listening", items: continuing, source: .continueListening(kind), compact: compactMusicLayout)
        }
        if kind != .podcasts, !catalog.recentlyAdded.isEmpty {
            LibraryPreviewSection(title: "Recently Added", items: catalog.recentlyAdded, source: .recentlyAdded(kind), compact: compactMusicLayout)
        }
    }

    @ViewBuilder
    private func libraryContent(_ catalog: LibraryCatalog) -> some View {
        switch kind {
        case .music:
            LibraryLinkRows(links: catalog.musicLinks, compact: compactMusicLayout)

            homeSections(catalog)

            if let featured = catalog.playlists.first {
                LibraryPreviewSection(
                    title: featured.title,
                    items: featured.items,
                    source: .playlist(featured.id),
                    compact: compactMusicLayout
                )
            }
        case .podcasts:
            PodcastSignInPrompt()

            homeSections(catalog)

            let queueCount = catalog.items(in: .upNext).count
            if queueCount > 0 {
                LibraryLinkRows(links: [
                    LibraryLink(
                        title: "Up Next",
                        icon: LibraryCollection.upNext.previewSymbol,
                        count: queueCount,
                        route: .collection(.upNext)
                    )
                ])
            }

            LibraryPreviewSection(
                title: "New Episodes",
                items: catalog.items(in: .newEpisodes),
                source: .newEpisodes,
                emptyMessage: "New episodes from your channels will appear here."
            )

            let savedCount = PublicPodcastLibraryEpisode.saved(in: savedPodcastEpisodes).count
            let downloadCount = podcastDownloads.downloads.filter { $0.publicPodcast != nil }.count
            PublicPodcastShelfLinks(savedCount: savedCount, downloadCount: downloadCount)

            let serverShows = session.libraryModel.shows
            let followed = PublicPodcast.follows(in: savedPodcastFollows).filter { show in
                !serverShows.contains { PodcastSearchResults.matches(show, $0) }
            }
            let channels = catalog.channels
            if !followed.isEmpty || !channels.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    SectionTitle("Channels")
                    PublicPodcastRows(shows: followed, serverLinks: channels)
                }
            }
        case .audiobooks:
            if let book = session.audiobookToResume {
                let source = catalog.source(for: book)
                AudiobookResumeSection(
                    book: book,
                    source: source,
                    upcomingBooks: source.upcomingItems(after: book, in: catalog.items(in: source))
                )
            }

            homeSections(catalog)

            VStack(alignment: .leading, spacing: 12) {
                SectionTitle("Authors")
                LibraryLinkRows(links: catalog.authors)
            }
        }
    }
}

extension View {
    func libraryDestinations(in tab: AppTab) -> some View {
        navigationDestination(for: LibraryRoute.self) {
            LibraryDestination(route: $0, tab: tab)
        }
        .navigationDestination(for: PublicPodcast.self) { PublicPodcastChannel(show: $0) }
        .navigationDestination(for: PublicPodcastShelf.self) { PublicPodcastShelfScreen(shelf: $0) }
    }
}

private struct LibraryDestination: View {
    @Environment(AppRouter.self) private var router
    @Environment(ListeningSession.self) private var session

    let route: LibraryRoute
    let tab: AppTab

    var body: some View {
        Group {
            switch route {
            case .index(let index):
                if let kind = route.browseKind {
                    LibraryIndexScreen(index: index, kind: kind)
                }
            case .collection(let collection):
                if let kind = route.browseKind {
                    LibraryCollectionScreen(collection: collection, kind: kind)
                } else if case .single(let id) = collection,
                          let item = session.library.first(where: { $0.id == id }) {
                    LibraryCollectionScreen(collection: collection, kind: item.kind)
                }
            case .item(let id, let collection):
                if let item = session.library.first(where: { $0.id == id }) {
                    let catalog = LibraryCatalog(session: session, kind: item.kind)
                    MediaDetailScreen(
                        item: item,
                        collection: catalog.items(in: collection),
                        librarySource: collection
                    )
                }
            }
        }
        .onAppear { router.recordLibraryRoute(route, in: tab) }
    }
}

struct MediaDetailScreen: View {
    @Environment(ListeningSession.self) private var session
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""
    @State private var isNarrow = false

    let item: MediaItem
    let collection: [MediaItem]
    var queueKind: MediaKind? = nil
    var librarySource: LibraryCollection? = nil

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }
    private var compactLayout: Bool { isNarrow && dynamicTypeSize <= .large }
    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var position: TimeInterval { session.position(for: item) }
    private var isCurrent: Bool { session.currentItem?.id == item.id }
    private var usesCurrentQueue: Bool { isCurrent && queueKind == nil }
    private var upcomingItems: [MediaItem] {
        librarySource?.upcomingItems(after: item, in: collection) ?? collection
    }
    private var isQueued: Bool { session.queue.contains { $0.id == item.id } }
    private var playTitle: String {
        if usesCurrentQueue && session.isPlaying { return "Now Playing" }
        return position > 0 && position < item.duration ? "Resume" : "Play"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let librarySource {
                PinnedSearchBar(prompt: searchPrompt(for: librarySource), query: $query)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
                    .frame(maxWidth: 650)
                    .frame(maxWidth: .infinity)
                    .background(theme.background)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: compactLayout ? 14 : 20) {
                    if searchTerm.isEmpty {
                        detailContent
                    } else {
                        if let librarySource {
                            LibrarySearchResults(
                                items: collection,
                                term: searchTerm,
                                source: { _ in librarySource },
                                currentItem: item,
                                clearQuery: { query = "" }
                            )
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, compactLayout ? 12 : 16)
                .padding(.bottom, 16)
                .frame(maxWidth: 650)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(theme.background.ignoresSafeArea())
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width <= 380
        } action: { isNarrow = $0 }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
    }

    private func searchPrompt(for source: LibraryCollection) -> String {
        switch source {
        case .album: "Search album"
        case .playlist: "Search playlist"
        case .channel, .upNext, .newEpisodes: "Search episodes"
        case .series: "Search books and chapters"
        case .songs, .favoriteSongs: "Search songs"
        case .single: "Search chapters"
        case .recentlyAdded(let kind), .continueListening(let kind): "Search \(kind.itemNoun)s"
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            MediaCover(artwork: item.artwork, radius: 24)
                .frame(maxWidth: compactLayout ? 224 : 330)
                .frame(maxWidth: .infinity)
                .padding(.bottom, compactLayout ? 6 : 14)

            ScreenTitle(item.title, pointSize: compactLayout ? 34 : 46)
            MediaByline(item: item)
                .font(compactLayout ? .body : .title3)
            if item.duration > 0 {
                Text(Duration.seconds(item.duration).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)))
                    .font(.subheadline)
                    .foregroundStyle(theme.secondary)
            }
        }

        if position > 0, position < item.duration {
            ProgressView(value: session.progress(for: item))
                .tint(theme.accent)
                .accessibilityLabel("Listening progress")
        }

        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            playButton
            if item.kind == .podcasts {
                if session.currentItem?.id != item.id { upNextButton }
            } else if isQueued || session.canEnqueue(item) {
                queueButton
            }
        }

        if !item.chapters.isEmpty {
            SectionTitle("Chapters")
            VStack(spacing: 8) {
                ForEach(item.chapters) { chapter in
                    Button {
                        if usesCurrentQueue {
                            session.play(item)
                        } else {
                            session.play(item, queue: upcomingItems, queueKind: queueKind)
                        }
                        session.selectChapter(chapter)
                    } label: {
                        ChapterRow(chapter: chapter, isCurrent: session.currentItem?.id == item.id && session.currentChapter?.id == chapter.id)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        if item.kind.isSpokenAudio {
            BookmarksSection(item: item) { position in
                if !isCurrent {
                    if usesCurrentQueue { session.play(item) } else { session.play(item, queue: upcomingItems, queueKind: queueKind) }
                }
                session.seek(to: position)
            }
        }
    }

    private var playButton: some View {
        let isPlaying = usesCurrentQueue && session.isPlaying
        return ListeningActionButton(playTitle, icon: isPlaying ? "headphones" : "play.fill") {
            if isPlaying {
                router.openPlayer()
            } else if usesCurrentQueue {
                session.play(item)
            } else {
                session.play(item, queue: upcomingItems, queueKind: queueKind)
            }
        }
        .contextMenu {
            if item.kind.isSpokenAudio {
                SpokenItemActions(item: item)
            } else {
                DownloadMenuButton(item: item)
            }
        }
    }

    private var upNextButton: some View {
        let queued = session.isInUpNext(item)
        return Button {
            if queued { session.removeFromUpNext(item) } else { session.queueEpisode(item, next: false) }
        } label: {
            Label(queued ? "In Up Next" : "Add to Up Next", systemImage: queued ? "checkmark" : "text.badge.plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.foreground)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 48)
                .listeningSurface(radius: 25, theme: theme)
        }
        .buttonStyle(.plain)
        .accessibilityHint(queued ? "Removes it from Up Next" : "")
        .accessibilityIdentifier("detail.upNext")
    }

    private var queueButton: some View {
        Button {
            session.enqueue(item)
        } label: {
            Label(isQueued ? "Queued" : "Add to queue", systemImage: isQueued ? "checkmark" : "text.line.first.and.arrowtriangle.forward")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.foreground)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 48)
                .listeningSurface(radius: 25, theme: theme)
        }
        .buttonStyle(.plain)
        .disabled(isQueued)
    }
}

struct MediaRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: MediaItem
    var trailingIcon: String? = "chevron.right"
    var context: String?
    var showsDuration = false

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))

        layout {
            MediaCover(artwork: item.artwork, radius: 10)
                .frame(width: 54, height: 54)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.headline)
                    .foregroundStyle(theme.foreground)
                Text(item.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(theme.secondary)
                if let context {
                    Text(context)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.accent)
                }
                if showsDuration && dynamicTypeSize.isAccessibilitySize {
                    durationLabel
                }
            }

            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 2)

                if showsDuration {
                    durationLabel
                }

                if let trailingIcon {
                    Image(systemName: trailingIcon)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(theme.icon)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .padding(.trailing, 6)
        .contentShape(.rect)
        .listeningSurface(radius: 15, theme: theme)
        .accessibilityElement(children: .combine)
    }

    private var durationLabel: some View {
        Text(formatTime(item.duration))
            .font(.caption.monospacedDigit())
            .foregroundStyle(theme.secondary)
    }
}

struct ChapterRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let chapter: Chapter
    var isCurrent = false

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))

        layout {
            if !dynamicTypeSize.isAccessibilitySize || isCurrent {
                Image(systemName: isCurrent ? "speaker.wave.2.fill" : "bookmark")
                    .foregroundStyle(isCurrent ? theme.accent : theme.icon)
                    .accessibilityHidden(true)
            }
            Text(chapter.title)
                .foregroundStyle(theme.foreground)
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 2)
            }
            Text(formatTime(chapter.start))
                .font(.caption.monospacedDigit())
                .foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .contentShape(.rect)
        .listeningSurface(radius: 14, theme: theme, highlighted: isCurrent)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

struct MediaCover: View {
    private let artwork: Artwork
    var radius: CGFloat

    /// Bundled interface artwork.
    init(name: String, radius: CGFloat) {
        artwork = Artwork(name)
        self.radius = radius
    }

    init(item: MediaItem, radius: CGFloat) {
        artwork = item.ref.isPublicPodcast ? Artwork(podcastURL: item.publicArtworkURL) : Artwork(item.artwork)
        self.radius = radius
    }

    /// Library artwork by content hash.
    init(artwork ref: ArtworkRef, radius: CGFloat) {
        artwork = Artwork(ref)
        self.radius = radius
    }

    var body: some View {
        Rectangle()
            .fill(.clear)
            .aspectRatio(1, contentMode: .fit)
            .overlay { artwork }
            .clipShape(.rect(cornerRadius: radius))
            .accessibilityHidden(true)
    }
}

struct ListeningActionButton: View {
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let icon: String
    let action: () -> Void

    init(_ title: String, icon: String, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(theme.onAccent)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(theme.accent, in: .capsule)
        }
        .buttonStyle(.plain)
    }
}

/// An empty library: signed out, it offers sign-in; signed in, the server simply has nothing
/// of this kind yet.
private struct LibraryEmptyState: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme
    @State private var account = AccountModel()
    let kind: MediaKind

    var body: some View {
        VStack(spacing: 14) {
            switch account.state {
            case .signedIn:
                ListeningEmptyState(
                    "No \(kind.title.lowercased()) yet",
                    systemImage: kind.icon,
                    message: "Saved \(kind.title.lowercased()) will appear here."
                )
            case .signedOut, .revoked, .disabled, .needsReenrollment:
                ListeningEmptyState(
                    "Not signed in",
                    systemImage: kind.icon,
                    message: "Sign into your MediaVault server to see your \(kind.title.lowercased())."
                )
                ListeningActionButton("Sign into MediaVault", icon: "qrcode.viewfinder") {
                    router.openSignIn()
                }
                .accessibilityIdentifier("library.signIn")
            }
        }
        .task { await account.bind(dependencies.account) }
    }
}

/// Podcasts stay usable signed out (public shows come straight from their RSS feeds), so
/// instead of the full-page empty state the Music and Audiobooks tabs show, the tab keeps its
/// content and leads with this card until the iPhone is signed into MediaVault.
private struct PodcastSignInPrompt: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(AppRouter.self) private var router
    @State private var account = AccountModel()
    @State private var hasLoadedAccount = false

    private var isSignedIn: Bool {
        if case .signedIn = account.state { true } else { false }
    }

    var body: some View {
        // A VStack, not a Group: it stays in the hierarchy while empty, so `.task` still runs.
        VStack(spacing: 14) {
            if hasLoadedAccount, !isSignedIn {
                ListeningEmptyState(
                    "Not signed in",
                    systemImage: MediaKind.podcasts.icon,
                    message: "Sign into your MediaVault server to see its podcasts and sync your listening. Public podcasts you follow still play without signing in."
                )
                ListeningActionButton("Sign into MediaVault", icon: "qrcode.viewfinder") {
                    router.openSignIn()
                }
                .accessibilityIdentifier("library.signIn")
            }
        }
        .task {
            await account.bind(dependencies.account)
            hasLoadedAccount = true
        }
    }
}

struct ListeningEmptyState: View {
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let systemImage: String
    var message: String?

    init(_ title: String, systemImage: String, message: String? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.message = message
    }

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.largeTitle)
                .foregroundStyle(theme.icon)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(theme.foreground)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(theme.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(24)
        .listeningSurface(radius: 18, theme: theme)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    func listeningSurface(radius: CGFloat, theme: NeptoneTheme, highlighted: Bool = false) -> some View {
        background(theme.surface, in: .rect(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(highlighted ? theme.accent : theme.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}
