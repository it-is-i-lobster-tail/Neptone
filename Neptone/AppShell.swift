import SwiftUI

struct AppShell: View {
    @Environment(AppRouter.self) private var router
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("showMusic") private var showMusic = true
    @AppStorage("showPodcasts") private var showPodcasts = true
    @AppStorage("showAudiobooks") private var showAudiobooks = true

    private var clockIsRunning: Bool { session.isPlaying && scenePhase == .active }
    private var showsMiniPlayer: Bool { session.currentItem != nil || !session.queue.isEmpty }

    var body: some View {
        @Bindable var router = router

        tabsWithMiniPlayer
            .tint(NeptoneTheme(colorScheme).accent)
            .sheet(item: $router.sheet) { _ in
                NowPlayingScreen()
                    .presentationDragIndicator(.visible)
            }
            .onChange(of: visibleTabs, initial: true) {
                router.selectedTab = visibleSelection
            }
            .task(id: clockIsRunning) {
                if clockIsRunning {
                    await runPlaybackClock()
                }
            }
    }

    private var tabsWithMiniPlayer: some View {
        Group {
            if #available(iOS 26.1, *) {
                tabs
                    .tabViewBottomAccessory(isEnabled: showsMiniPlayer) {
                        MiniPlayer()
                    }
            } else {
                tabs
                    .tabViewBottomAccessory {
                        if showsMiniPlayer {
                            MiniPlayer()
                        }
                    }
            }
        }
    }

    private var tabs: some View {
        @Bindable var router = router

        return TabView(selection: selection) {
            mediaTab(.music, path: $router.musicPath)
                .hidden(!showMusic)
            mediaTab(.podcasts, path: $router.podcastsPath)
                .hidden(!showPodcasts)
            mediaTab(.audiobooks, path: $router.audiobooksPath)
                .hidden(!showAudiobooks)

            Tab("Settings", systemImage: "gearshape", value: AppTab.settings, role: settingsRole) {
                NavigationStack(path: $router.settingsPath) {
                    SettingsScreen()
                        .libraryDestinations(in: .settings)
                }
            }
        }
        .tabBarMinimizeBehavior(.never)
    }

    private var visibleTabs: [AppTab] {
        let mediaTabs: [(AppTab, Bool)] = [
            (.media(.music), showMusic),
            (.media(.podcasts), showPodcasts),
            (.media(.audiobooks), showAudiobooks),
        ]
        return mediaTabs.compactMap { tab, isVisible in isVisible ? tab : nil } + [.settings]
    }

    private var visibleSelection: AppTab {
        let selectedTab = router.selectedTab
        return visibleTabs.contains(selectedTab) ? selectedTab : visibleTabs.first ?? .settings
    }

    private var selection: Binding<AppTab> {
        // SwiftUI requires the selection to be visible during the tab update itself.
        Binding(
            get: { visibleSelection },
            set: { router.selectedTab = $0 }
        )
    }

    private var settingsRole: TabRole? {
        #if compiler(>=6.4)
        if #available(iOS 27, *), visibleTabs.count > 1 { return .prominent }
        #endif
        return nil
    }

    private func mediaTab(_ kind: MediaKind, path: Binding<NavigationPath>) -> some TabContent<AppTab> {
        Tab(kind.title, systemImage: kind.icon, value: AppTab.media(kind)) {
            NavigationStack(path: path) {
                LibraryScreen(kind: kind)
                    .libraryDestinations(in: .media(kind))
                    .navigationDestination(for: MediaTabRoute.self) { route in
                        switch route {
                        case .neptune: NeptuneScreen()
                        }
                    }
                    .navigationDestination(for: NeptuneRoute.self) { route in
                        NeptuneDestinationScreen(route: route)
                    }
            }
        }
    }

    private func runPlaybackClock() async {
        let clock = ContinuousClock()
        var lastTick = clock.now

        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }

            let now = clock.now
            let elapsed = (now - lastTick).components
            session.advance(by: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            lastTick = now
        }
    }
}

private struct MiniPlayer: View {
    @Environment(AppRouter.self) private var router
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        if let item = session.currentItem ?? session.queue.first {
            HStack(spacing: 4) {
                Button {
                    router.openPlayer()
                } label: {
                    HStack(spacing: 10) {
                        Artwork(item.artwork)
                            .frame(width: 36, height: 36)
                            .clipShape(.rect(cornerRadius: 7))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                            Text(session.currentItem == nil ? "Up Next" : session.currentChapter?.title ?? item.subtitle)
                                .font(.caption)
                                .foregroundStyle(theme.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Now Playing, \(item.title)")
                .accessibilityIdentifier("mini-player")

                Button {
                    session.togglePlayback()
                } label: {
                    Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.foreground)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.isPlaying ? "Pause" : "Play")
                .accessibilityIdentifier("mini-player-play-pause")
            }
            .padding(.leading, 11)
            .padding(.trailing, 4)
        }
    }
}
