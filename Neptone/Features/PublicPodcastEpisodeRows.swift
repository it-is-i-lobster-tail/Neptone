import SwiftUI

struct PublicPodcastEpisodeRows: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.dependencies) private var dependencies
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(PublicPodcastLibraryEpisode.savedKey) private var savedData = Data()
    @State private var downloads = DownloadsModel()

    let episodes: [PublicPodcastLibraryEpisode]
    var showsChannel = false

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let saved = Set(PublicPodcastLibraryEpisode.saved(in: savedData).map(\.id))
        let records = Dictionary(uniqueKeysWithValues: downloads.downloads.map { ($0.ref, $0) })
        LibraryGroupedRows(episodes, dividerInset: 16) { entry in
            let record = records[entry.id]
            HStack(spacing: 0) {
                Button {
                    let upcoming = episodes.drop(while: { $0.id != entry.id }).dropFirst()
                    session.play(entry.item, queue: upcoming.map(\.item))
                } label: {
                    episodeLabel(entry, record: record, theme: theme)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("public-podcast-episode")

                Menu {
                    downloadActions(entry, record: record)
                    Button {
                        toggleSaved(entry)
                    } label: {
                        if saved.contains(entry.id) {
                            Label("Remove from Saved", systemImage: "bookmark.slash")
                        } else {
                            Label("Save for Later", systemImage: "bookmark")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Episode options")
                .accessibilityIdentifier("public-podcast-episode-options")
            }
            .padding(.trailing, 4)
        }
        .task { await downloads.bind(dependencies.downloads) }
    }

    @ViewBuilder
    private func downloadActions(_ entry: PublicPodcastLibraryEpisode, record: DownloadRecord?) -> some View {
        if let record {
            switch record.state {
            case .completed:
                Button("Remove Download", systemImage: "trash", role: .destructive) { downloads.remove(entry.id) }
            case .failed, .paused:
                Button(record.state == .failed ? "Retry Download" : "Resume Download",
                       systemImage: "arrow.down.circle") { downloads.resume(entry.id) }
                Button("Remove Download", systemImage: "trash", role: .destructive) { downloads.remove(entry.id) }
            default:
                Button("Cancel Download", systemImage: "xmark.circle", role: .destructive) { downloads.remove(entry.id) }
            }
        } else {
            Button("Download", systemImage: "arrow.down.circle") {
                let request = DownloadRequest(ref: entry.id, title: entry.episode.title,
                                              audioVersion: "", expectedDigest: nil, publicPodcast: entry)
                Task { try? await dependencies.downloads.enqueue(request) }
            }
        }
    }

    private func toggleSaved(_ entry: PublicPodcastLibraryEpisode) {
        var current = PublicPodcastLibraryEpisode.saved(in: savedData)
        if let index = current.firstIndex(where: { $0.id == entry.id }) {
            current.remove(at: index)
        } else {
            current.insert(entry, at: 0)
        }
        if let encoded = try? JSONEncoder().encode(current) { savedData = encoded }
    }

    private func episodeLabel(_ entry: PublicPodcastLibraryEpisode, record: DownloadRecord?, theme: NeptoneTheme) -> some View {
        let episode = entry.episode
        let date = episode.publishedAt?.formatted(.dateTime.month(.abbreviated).day().year())
        let duration = episode.duration > 0 ? Duration.seconds(episode.duration).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)
        ) : nil
        let metadata = [date, duration].compactMap { $0 }.joined(separator: " · ")

        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(episode.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                if showsChannel {
                    Text(entry.show.title).font(.footnote).foregroundStyle(theme.secondary)
                }
                if !metadata.isEmpty {
                    Text(metadata).font(.footnote).foregroundStyle(theme.secondary)
                }
                if let record {
                    downloadStatus(record).font(.footnote).foregroundStyle(theme.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "play.circle.fill")
                .font(.title2)
                .foregroundStyle(theme.accent)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 16)
        .padding(.leading, 16)
        .contentShape(.rect)
    }

    @ViewBuilder
    private func downloadStatus(_ record: DownloadRecord) -> some View {
        switch record.state {
        case .completed: Label("Downloaded", systemImage: "arrow.down.circle.fill")
        case .failed: Text(record.failureReason ?? "Download failed")
        case .waitingForWiFi: Text("Waiting for Wi-Fi")
        case .waitingForStorage: Text(record.failureReason ?? "Waiting for storage")
        case .paused: Text("Download paused")
        case .verifying: Text("Verifying download")
        case .queued: Text("Download queued")
        case .downloading:
            ProgressView(value: record.fractionCompleted) { Text("Downloading") }
        }
    }
}

enum PublicPodcastShelf: Hashable {
    case saved, downloads

    var title: String { self == .saved ? "Saved for Later" : "Downloads" }
    var icon: String { self == .saved ? "bookmark" : "arrow.down.circle" }
}

struct PublicPodcastShelfLinks: View {
    @Environment(\.colorScheme) private var colorScheme
    let savedCount: Int
    let downloadCount: Int

    var body: some View {
        if savedCount > 0 || downloadCount > 0 {
            let theme = NeptoneTheme(colorScheme)
            VStack(spacing: 0) {
                if savedCount > 0 { link(.saved, count: savedCount, theme: theme) }
                if savedCount > 0 && downloadCount > 0 { Divider().padding(.horizontal, 13) }
                if downloadCount > 0 { link(.downloads, count: downloadCount, theme: theme) }
            }
            .listeningSurface(radius: 16, theme: theme)
        }
    }

    private func link(_ shelf: PublicPodcastShelf, count: Int, theme: NeptoneTheme) -> some View {
        NavigationLink(value: shelf) {
            HStack(spacing: 12) {
                Label(shelf.title, systemImage: shelf.icon)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(count, format: .number).font(.subheadline.monospacedDigit())
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
            }
            .foregroundStyle(theme.secondary)
            .padding(.horizontal, 13)
            .frame(minHeight: 49)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct PublicPodcastShelfScreen: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(PublicPodcastLibraryEpisode.savedKey) private var savedData = Data()
    @State private var downloads = DownloadsModel()

    let shelf: PublicPodcastShelf

    var body: some View {
        let episodes = shelf == .saved ? PublicPodcastLibraryEpisode.saved(in: savedData)
            : downloads.downloads.reversed().compactMap(\.publicPodcast)
        LibraryScroll {
            if episodes.isEmpty {
                ListeningEmptyState(shelf == .saved ? "No saved episodes" : "No downloads", systemImage: shelf.icon)
            } else {
                PublicPodcastEpisodeRows(episodes: episodes, showsChannel: true)
            }
        }
        .background(NeptoneTheme(colorScheme).background.ignoresSafeArea())
        .navigationTitle(shelf.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .task {
            if shelf == .downloads { await downloads.bind(dependencies.downloads) }
        }
    }
}
