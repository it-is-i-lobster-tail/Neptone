import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Lamplight"
        case .dark: "Observatory"
        }
    }

    var detail: String {
        switch self {
        case .system: "Follow iPhone appearance"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon.stars"
        }
    }

    var keywords: String {
        switch self {
        case .system: "system automatic auto follow iPhone device display mode"
        case .light: "light day warm cream theme mode"
        case .dark: "dark night dark mode midnight theme"
        }
    }
}

struct AppearanceSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("appearance") private var appearance: AppAppearance = .system

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            Section {
                ForEach(AppAppearance.allCases) { option in
                    Button {
                        appearance = option
                    } label: {
                        HStack {
                            SettingsLabel(option.title, symbol: option.symbol, detail: option.detail)
                            Spacer()
                            if appearance == option {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(theme.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .accessibilityAddTraits(appearance == option ? .isSelected : [])
                }
            } footer: {
                Text("System switches between Lamplight and Observatory with your iPhone.")
                    .foregroundStyle(theme.secondary)
            }
            .settingsRows(theme)
        }
        .settingsForm(theme)
        .settingsPage("Appearance")
    }
}

extension MediaKind {
    /// What the tab's switch does, under its name in Settings › Tabs.
    var tabDetail: String {
        switch self {
        case .music: "Songs, albums, artists and playlists in the tab bar."
        case .podcasts: "Shows you follow and their episodes in the tab bar."
        case .audiobooks: "Your books and where you left off in the tab bar."
        }
    }

    var tabSearchKeywords: String {
        switch self {
        case .music: "show hide tab navigation songs albums artists"
        case .podcasts: "show hide tab navigation podcast shows episodes"
        case .audiobooks: "show hide tab navigation audiobook audio books chapters"
        }
    }
}

struct TabSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("showMusic") private var showMusic = true
    @AppStorage("showPodcasts") private var showPodcasts = true
    @AppStorage("showAudiobooks") private var showAudiobooks = true

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            Section {
                ForEach(MediaKind.allCases) { tab in
                    Toggle(isOn: selection(for: tab)) {
                        SettingsLabel(tab.title, symbol: tab.icon, detail: tab.tabDetail)
                    }
                }
            } footer: {
                Text("Choose which listening tabs appear in the tab bar.")
                    .foregroundStyle(theme.secondary)
            }
            .settingsRows(theme)
        }
        .settingsForm(theme)
        .settingsPage("Tabs")
    }

    private func selection(for tab: MediaKind) -> Binding<Bool> {
        switch tab {
        case .music: $showMusic
        case .podcasts: $showPodcasts
        case .audiobooks: $showAudiobooks
        }
    }
}
