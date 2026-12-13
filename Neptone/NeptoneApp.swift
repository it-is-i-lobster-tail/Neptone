import SwiftUI

@main
struct NeptoneApp: App {
    @State private var router: AppRouter
    @State private var session: ListeningSession
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @Environment(\.scenePhase) private var scenePhase
    private let dependencies: AppDependencies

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
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS may have torn down the transport's loopback socket while suspended.
            guard phase == .active, let transport = dependencies.transport else { return }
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
    /// `-useMockData` runs on the demo catalog; otherwise the app uses the on-device store.
    /// `--empty-library` and `--neptune-unavailable` shape the demo for screenshots and tests.
    static func forLaunch(arguments: [String]) -> AppDependencies {
        let neptuneUnavailable = arguments.contains("--neptune-unavailable")
        guard !arguments.contains("-useMockData") else {
            return .mock(emptyLibrary: arguments.contains("--empty-library"), neptuneUnavailable: neptuneUnavailable)
        }
        do {
            var live = try AppDependencies.live()
            live.neptuneUnavailable = neptuneUnavailable
            return live
        } catch {
            // The store couldn't open (e.g. disk full). Run on an empty in-memory store rather
            // than crash; nothing is lost because nothing could be written.
            assertionFailure("Opening the store failed: \(error)")
            return (try? AppDependencies.live(database: AppDatabase.inMemory())) ?? .mock(emptyLibrary: true)
        }
    }
}
