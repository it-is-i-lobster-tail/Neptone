import SwiftUI

struct PodcastSearchResults: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.dependencies) private var dependencies
    @State private var downloads = DownloadsModel()
    @State private var catalogResult: (term: String, hits: [CatalogHit])?
    @State private var directoryRetry = 0
    @State private var directoryResult: (term: String, shows: [PublicPodcast]?)?

    let term: String
    let followed: [PublicPodcast]

    var body: some View {
        let library = session.libraryModel
        let remoteHits = catalogResult?.term == term ? catalogResult?.hits ?? [] : []
        let localHits = library.shows.filter {
            $0.title.localizedStandardContains(term) || $0.author?.localizedStandardContains(term) == true
        }.map(CatalogHit.show) + library.episodes.filter {
            $0.title.localizedStandardContains(term)
        }.map(CatalogHit.episode)
        let completedDownloads = downloads.downloads.filter { $0.state == .completed }
        let completed = Set(completedDownloads.map(\.ref))
        let groups = Self.rank(localHits + remoteHits, shows: library.shows, episodes: library.episodes, downloaded: completed)
        let followedMatches = followed.filter { $0.matches(term) }
        let followedIDs = Set(followed.map(\.id))
        let publicDownloads = completedDownloads.compactMap(\.publicPodcast).filter {
            $0.episode.title.localizedStandardContains(term) || $0.show.matches(term)
        }
        let followedDownloads = publicDownloads.filter { followedIDs.contains($0.show.id) }
        let otherDownloads = publicDownloads.filter { !followedIDs.contains($0.show.id) }
        let needsDirectory = term.count >= 3
        let directory = directoryResult?.term == term ? directoryResult : nil
        let knownShows = library.shows + remoteHits.compactMap { if case .show(let show) = $0 { show } else { nil } }
        let publicMatches = (directory?.shows ?? []).filter { candidate in
            !followed.contains { $0.id == candidate.id || $0.feedURL == candidate.feedURL }
                && !knownShows.contains { Self.matches(candidate, $0) }
        }

        Group {
            catalogSection("Following", hits: groups[.following] ?? [],
                           publicShows: followedMatches, publicEpisodes: followedDownloads)
            catalogSection("Downloaded", hits: groups[.downloaded] ?? [], publicEpisodes: otherDownloads)
            catalogSection("From Your Server", hits: groups[.catalog] ?? [])
            if !publicMatches.isEmpty {
                SectionTitle("Discover Podcasts").accessibilityAddTraits(.isHeader)
                PublicPodcastRows(shows: publicMatches)
            }
            if needsDirectory, directory == nil {
                ProgressView("Searching Apple Podcasts")
                    .frame(maxWidth: .infinity, minHeight: 72)
            } else if needsDirectory, directory?.shows == nil {
                Label("Apple Podcasts search is unavailable.", systemImage: "wifi.exclamationmark")
                    .font(.footnote)
                Button("Retry Search") {
                    directoryResult = nil
                    directoryRetry += 1
                }
            } else if groups.isEmpty, followedMatches.isEmpty, publicMatches.isEmpty, publicDownloads.isEmpty,
                      dependencies.catalogService == nil || catalogResult?.term == term {
                ListeningEmptyState("No results", systemImage: "magnifyingglass",
                    message: needsDirectory ? nil : "Enter at least three characters to discover podcasts.")
            }
        }
        .task { await downloads.bind(dependencies.downloads) }
        .task(id: term) {
            guard let service = dependencies.catalogService else { return }
            do { try await Task.sleep(for: ServerSearchResults.debounce) } catch { return }
            let result = await service.search(term, limit: 100, podcastsOnly: true)
            guard !Task.isCancelled else { return }
            catalogResult = (term, result.isLocal ? [] : result.hits)
        }
        .task(id: DirectoryQuery(term: term, retry: directoryRetry)) {
            guard needsDirectory else { return }
            do {
                try await Task.sleep(for: .milliseconds(650))
                let shows = try await PodcastDirectory.shared.search(term)
                guard !Task.isCancelled else { return }
                directoryResult = (term, shows)
            } catch {
                guard !Task.isCancelled else { return }
                directoryResult = (term, nil)
            }
        }
    }

    @ViewBuilder
    private func catalogSection(_ title: String, hits: [CatalogHit], publicShows: [PublicPodcast] = [],
                                publicEpisodes: [PublicPodcastLibraryEpisode] = []) -> some View {
        if !hits.isEmpty || !publicShows.isEmpty || !publicEpisodes.isEmpty {
            let catalog = LibraryCatalog(session: session, kind: .podcasts)
            let items = hits.compactMap { hit -> MediaItem? in
                guard case .episode(let episode) = hit else { return nil }
                return session.libraryModel.item(for: episode.ref) ?? MediaItem(episode)
            }
            let links = hits.compactMap { hit -> LibraryLink? in
                guard case .show(let show) = hit else { return nil }
                return LibraryLink(title: show.title, subtitle: show.author, artwork: show.artwork,
                                   route: .collection(.channel(show.title)))
            }
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title).accessibilityAddTraits(.isHeader)
                if !links.isEmpty { LibraryLinkRows(links: links) }
                if !publicShows.isEmpty { PublicPodcastRows(shows: publicShows) }
                if !items.isEmpty { LibraryMediaRows(items: items, source: catalog.source(for:), downloads: downloads) }
                if !publicEpisodes.isEmpty { PublicPodcastEpisodeRows(episodes: publicEpisodes, showsChannel: true) }
            }
        }
    }

    private struct DirectoryQuery: Equatable {
        let term: String
        let retry: Int
    }

    enum Rank { case following, downloaded, catalog }

    static func rank(_ hits: [CatalogHit], shows: [Show], episodes: [Episode], downloaded: Set<MediaRef>) -> [Rank: [CatalogHit]] {
        var followedShows = Set(shows.filter(\.isFollowed).map(\.id))
        let knownShows = Set(shows.map(\.id))
        for case .show(let show) in hits where show.isFollowed && !knownShows.contains(show.id) {
            followedShows.insert(show.id)
        }
        let searchedEpisodes = hits.compactMap { hit -> Episode? in
            if case .episode(let episode) = hit { return episode }
            return nil
        }
        let downloadedShows = Set((episodes + searchedEpisodes).filter { downloaded.contains($0.ref) }.map(\.showID))
        var seenShows = Set<String>()
        var seenEpisodes = Set<String>()
        var groups: [Rank: [CatalogHit]] = [:]
        for hit in hits {
            let isFollowed: Bool
            let isDownloaded: Bool
            switch hit {
            case .show(let show):
                guard seenShows.insert(show.id).inserted else { continue }
                isFollowed = followedShows.contains(show.id)
                isDownloaded = downloadedShows.contains(show.id)
            case .episode(let episode):
                guard seenEpisodes.insert(episode.id).inserted else { continue }
                isFollowed = followedShows.contains(episode.showID)
                isDownloaded = downloaded.contains(episode.ref)
            default:
                continue
            }
            let rank: Rank = isFollowed ? .following : isDownloaded ? .downloaded : .catalog
            groups[rank, default: []].append(hit)
        }
        return groups
    }

    static func matches(_ candidate: PublicPodcast, _ show: Show) -> Bool {
        normalizedTitle(candidate.title) == normalizedTitle(show.title)
            && (show.author == nil || candidate.publisher.isEmpty
                || show.author?.localizedCaseInsensitiveCompare(candidate.publisher) == .orderedSame)
    }

    private static func normalizedTitle(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}

struct PublicPodcastRows: View {
    @Environment(\.colorScheme) private var colorScheme
    let shows: [PublicPodcast]
    var serverLinks: [LibraryLink] = []

    private enum Channel: Identifiable {
        case publicShow(PublicPodcast)
        case server(LibraryLink)

        var id: AnyHashable {
            switch self {
            case .publicShow(let show): AnyHashable(show.id)
            case .server(let link): AnyHashable(link.id)
            }
        }
    }

    var body: some View {
        let rows = shows.map(Channel.publicShow) + serverLinks.map(Channel.server)
        LibraryGroupedRows(rows, dividerInset: 13) { row in
            switch row {
            case .publicShow(let show):
                NavigationLink(value: show) {
                    label(show.title, subtitle: show.publisher) { Artwork(podcastURL: show.artworkURL) }
                }
                .buttonStyle(.plain)
            case .server(let link):
                NavigationLink(value: link.route) {
                    label(link.title, subtitle: link.subtitle) {
                        if let artwork = link.artwork {
                            Artwork(artwork)
                        } else {
                            Artwork(podcastURL: nil)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func label(_ title: String, subtitle: String?, @ViewBuilder artwork: () -> some View) -> some View {
        let theme = NeptoneTheme(colorScheme)
        return HStack(spacing: 12) {
            artwork()
                .frame(width: 40, height: 40)
                .clipShape(.rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(theme.foreground)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(theme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(theme.secondary)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .contentShape(.rect)
    }
}

struct PublicPodcastChannel: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(PublicPodcast.followsKey) private var savedFollows = Data()
    @State private var episodes: [PublicPodcastEpisode]?
    @State private var loadFailed = false

    let show: PublicPodcast

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let isFollowing = PublicPodcast.follows(in: savedFollows).contains { $0.id == show.id }
        LibraryScroll {
            HStack(alignment: .center, spacing: 14) {
                Artwork(podcastURL: show.artworkURL)
                    .frame(width: 72, height: 72)
                    .clipShape(.rect(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 6) {
                    Text(show.title).font(.title2.weight(.semibold))
                    Text(show.publisher).font(.subheadline).foregroundStyle(theme.secondary)
                }
            }
            Button {
                var follows = PublicPodcast.follows(in: savedFollows).filter { $0.id != show.id }
                if !isFollowing { follows.append(show) }
                if let data = try? JSONEncoder().encode(follows) { savedFollows = data }
            } label: {
                Label(isFollowing ? "Unfollow" : "Follow", systemImage: isFollowing ? "minus" : "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isFollowing ? theme.foreground : theme.onAccent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .background(isFollowing ? theme.surface : theme.accent, in: .capsule)
                    .overlay {
                        if isFollowing {
                            Capsule().strokeBorder(theme.border).allowsHitTesting(false)
                        }
                    }
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isFollowing ? "Following" : "Not following")
            if let episodes, !episodes.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    SectionTitle("Episodes").accessibilityAddTraits(.isHeader)
                    PublicPodcastEpisodeRows(episodes: episodes.map {
                        PublicPodcastLibraryEpisode(show: show, episode: $0)
                    })
                }
            } else if loadFailed {
                ListeningEmptyState("Couldn't load episodes", systemImage: "wifi.exclamationmark")
                Button("Retry") { Task { await load() } }
            } else if episodes != nil {
                ListeningEmptyState("No episodes available", systemImage: "mic.slash")
            } else {
                ProgressView("Loading episodes")
            }
        }
        .background(theme.background.ignoresSafeArea())
        .navigationTitle(show.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .task { await load() }
    }

    private func load() async {
        loadFailed = false
        do {
            let results = try await PodcastDirectory.episodes(for: show)
            guard !Task.isCancelled else { return }
            episodes = results
        } catch {
            if !Task.isCancelled { loadFailed = true }
        }
    }
}
