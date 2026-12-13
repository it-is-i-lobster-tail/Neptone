import SwiftUI

@main
struct NeptoneApp: App {
    @State private var router: AppRouter
    @State private var session: ListeningSession
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @Environment(\.scenePhase) private var scenePhase
    private let dependencies: AppDependencies
    @State private var startupIssueDismissed = false

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        let router = AppRouter()
        let dependencies = AppDependencies.forLaunch(arguments: arguments)
        self.dependencies = dependencies
        _router = State(initialValue: router)
        _session = State(initialValue: ListeningSession(
            dependencies: dependencies,
            showPlayer: { router.openPlayer() }
        ))

        if arguments.contains("--observatory") {
            appearance = .dark
        } else if arguments.contains("--lamplight") {
            appearance = .light
        }
    }

    var body: some Scene {
        WindowGroup {
            AppShell()
                .environment(router)
                .environment(session)
                .environment(\.dependencies, dependencies)
                .environment(\.artworkResolver, dependencies.artwork)
                .preferredColorScheme(colorScheme)
                .task {
                    if session.systemIntegration == nil {
                        session.systemIntegration = SystemPlaybackIntegration(session: session, artwork: dependencies.artwork)
                    }
                    await session.libraryModel.start()
                }
                .task { await dependencies.runBackgroundServices() }
                .alert("Library Unavailable", isPresented: .constant(dependencies.startupIssue != nil && !startupIssueDismissed)) {
                    Button("OK") { startupIssueDismissed = true }
                } message: {
                    Text(dependencies.startupIssue ?? "")
                }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            dependencies.server?.requestRefresh() // pull what changed while in the background
            // iOS may have torn down the transport's loopback socket while suspended.
            guard let transport = dependencies.transport else { return }
            Task {
                await transport.sceneWillEnterForeground()
                _ = try? await transport.renewIfDue()
            }
        }
    }

    private var colorScheme: ColorScheme? {
        switch appearance {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension AppDependencies {
    /// Debug builds: `-useMockData` runs on the demo catalog (`--empty-library` and
    /// `--neptune-unavailable` shape it for screenshots and tests), `--isolated-store` runs
    /// the real app on an empty throwaway store (a fresh install, for UI tests), and
    /// `--fake-server` runs the real repositories, sync and API client against an in-memory
    /// NeptoneD (`FakeNeptoneServer`), signed in.
    /// Release builds ignore all of these and always use the on-device store.
    static func forLaunch(arguments: [String]) -> AppDependencies {
        #if DEBUG
        let neptuneUnavailable = arguments.contains("--neptune-unavailable")
        if arguments.contains("-useMockData") {
            return .mock(emptyLibrary: arguments.contains("--empty-library"), neptuneUnavailable: neptuneUnavailable)
        }
        let scenario = UserDefaults.standard.string(forKey: "fakeScenario").flatMap(FakeScenario.init(rawValue:))
        if arguments.contains("--fake-server"), var connected = AppDependencies.fakeServer(scenario: scenario) {
            connected.neptuneUnavailable = neptuneUnavailable
            return connected
        }
        if arguments.contains("--isolated-store"), var isolated = AppDependencies.isolated() {
            isolated.neptuneUnavailable = neptuneUnavailable
            return isolated
        }
        #else
        let neptuneUnavailable = false
        #endif
        do {
            var live = try AppDependencies.live()
            live.neptuneUnavailable = neptuneUnavailable
            return live
        } catch {
            // The store couldn't open (a newer version's database, disk full…). Run on an
            // empty store that touches neither the database file nor the Keychain, and say so.
            var fallback = AppDependencies.isolated()!
            fallback.startupIssue = (error as? LocalizedError)?.errorDescription
                ?? "Neptone couldn’t open your library. Nothing has been changed; try restarting Neptone."
            return fallback
        }
    }
}
