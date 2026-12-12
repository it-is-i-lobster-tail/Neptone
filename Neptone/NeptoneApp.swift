import SwiftUI

@main
struct NeptoneApp: App {
    @State private var router: AppRouter
    @State private var session: ListeningSession
    @AppStorage("appearance") private var appearance: AppAppearance = .system

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        let router = AppRouter()
        _router = State(initialValue: router)
        _session = State(initialValue: ListeningSession(
            isLibraryEmpty: arguments.contains("--empty-library"),
            neptuneUnavailable: arguments.contains("--neptune-unavailable"),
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
                .preferredColorScheme(colorScheme)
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
