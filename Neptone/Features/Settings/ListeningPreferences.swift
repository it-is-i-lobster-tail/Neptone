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
    @State private var query = ""

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let search = SettingsSearch(query)
        let options = AppAppearance.allCases.filter { search.matches($0.title, $0.detail, $0.keywords) }

        VStack(spacing: 0) {
            SettingsPageSearchBar(prompt: "Search Appearance", query: $query)

            Form {
                if !options.isEmpty {
                    Section {
                        ForEach(options) { option in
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
                    }
                    .settingsRows(theme)
                }
            }
            .settingsForm(theme)
            .overlay {
                if options.isEmpty {
                    ContentUnavailableView.search(text: search.text)
                }
            }
        }
        .background(theme.background)
        .settingsPage("Appearance")
    }
}

extension MediaKind {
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
    @State private var query = ""

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let search = SettingsSearch(query)
        let tabs = MediaKind.allCases.filter { search.matches($0.title, $0.tabSearchKeywords) }

        VStack(spacing: 0) {
            SettingsPageSearchBar(prompt: "Search Tabs", query: $query)

            Form {
                if !tabs.isEmpty {
                    Section {
                        ForEach(tabs) { tab in
                            Toggle(isOn: selection(for: tab)) {
                                SettingsLabel(tab.title, symbol: tab.icon)
                            }
                        }
                    } footer: {
                        Text("Choose which listening tabs appear in the tab bar.")
                            .foregroundStyle(theme.secondary)
                    }
                    .settingsRows(theme)
                }
            }
            .settingsForm(theme)
            .overlay {
                if tabs.isEmpty {
                    ContentUnavailableView.search(text: search.text)
                }
            }
        }
        .background(theme.background)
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
