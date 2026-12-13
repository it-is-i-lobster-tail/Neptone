import SwiftUI

enum AppTab: Hashable {
    case media(MediaKind)
    case settings
}

enum AppSheet: Identifiable {
    case player

    var id: Self { self }
}

@MainActor
@Observable
final class AppRouter {
    var selectedTab: AppTab = .media(.music)
    var musicPath = NavigationPath() {
        didSet { pruneLibraryRoutes(in: .media(.music), depth: musicPath.count) }
    }
    var podcastsPath = NavigationPath() {
        didSet { pruneLibraryRoutes(in: .media(.podcasts), depth: podcastsPath.count) }
    }
    var audiobooksPath = NavigationPath() {
        didSet { pruneLibraryRoutes(in: .media(.audiobooks), depth: audiobooksPath.count) }
    }
    var settingsPath = NavigationPath() {
        didSet { pruneLibraryRoutes(in: .settings, depth: settingsPath.count) }
    }
    var sheet: AppSheet?
    /// "New Playlist…": the name prompt shows over whatever is on top.
    var newPlaylist: NewPlaylistRequest?
    /// The playlist editor shows its own errors while it's open.
    var isEditingPlaylist = false

    @ObservationIgnored private var libraryRoutes: [AppTab: [Int: LibraryRoute]] = [:]

    func openPlayer() {
        sheet = .player
    }

    /// Settings › NeptoneD with the sign-in sheet open.
    func openSignIn() {
        selectedTab = .settings
        var path = NavigationPath()
        path.append(SettingsPage.account(opensSignIn: true))
        settingsPath = path
    }

    /// A Settings page, from elsewhere in the app (the library's sync status line).
    func openSettings(_ page: SettingsPage) {
        selectedTab = .settings
        var path = NavigationPath()
        path.append(page)
        settingsPath = path
    }

    func dismissPlayer() {
        sheet = nil
    }

    func openMusicLibrary(_ route: LibraryRoute, isMusicTabVisible: Bool) {
        openLibrary(route, in: isMusicTabVisible ? .media(.music) : selectedTab)
    }

    func openCreator(for item: MediaItem) {
        guard !item.creator.isEmpty else { return }

        let route: LibraryRoute = switch item.kind {
        case .music: .index(.artist(item.creator))
        case .podcasts: .collection(.channel(item.creator))
        case .audiobooks: .index(.author(item.creator))
        }
        openLibrary(route, in: visibleTab(for: item.kind))
    }

    func openAlbum(for item: MediaItem) {
        guard item.kind == .music, let album = item.collectionTitle else { return }
        openLibrary(
            .collection(.album(artist: item.creator, title: album)),
            in: visibleTab(for: .music)
        )
    }

    func recordLibraryRoute(_ route: LibraryRoute, in tab: AppTab) {
        let depth = self[keyPath: path(for: tab)].count
        libraryRoutes[tab, default: [:]][depth] = route
    }

    private func openLibrary(_ route: LibraryRoute, in tab: AppTab) {
        let path = path(for: tab)
        let depth = self[keyPath: path].count
        if let existing = libraryRoutes[tab]?.filter({ $0.value == route }).keys.max() {
            if existing < depth {
                self[keyPath: path].removeLast(depth - existing)
            }
        } else {
            self[keyPath: path].append(route)
        }
        selectedTab = tab
        dismissPlayer()
    }

    private func pruneLibraryRoutes(in tab: AppTab, depth: Int) {
        guard let routes = libraryRoutes[tab], routes.keys.contains(where: { $0 > depth }) else { return }
        libraryRoutes[tab] = routes.filter { $0.key <= depth }
    }

    private func visibleTab(for kind: MediaKind) -> AppTab {
        let preference: String = switch kind {
        case .music: "showMusic"
        case .podcasts: "showPodcasts"
        case .audiobooks: "showAudiobooks"
        }
        let isVisible = UserDefaults.standard.object(forKey: preference) as? Bool ?? true
        return isVisible ? .media(kind) : selectedTab
    }

    private func path(for tab: AppTab) -> ReferenceWritableKeyPath<AppRouter, NavigationPath> {
        switch tab {
        case .media(.music): \.musicPath
        case .media(.podcasts): \.podcastsPath
        case .media(.audiobooks): \.audiobooksPath
        case .settings: \.settingsPath
        }
    }
}
