import SwiftUI

enum SettingsPage: Hashable {
    case appearance
    case tabs
    case downloads
    case streaming
    case sync
    case account(opensSignIn: Bool)
    case faq(FAQEntry?)
}

struct SettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @State private var query = ""
    @State private var sync = SyncModel()

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        let search = SettingsSearch(query)
        let settings = search.isEmpty ? [] : settingMatches(for: search)
        let questions = search.isEmpty ? [] : FAQTopic.matches(search)

        VStack(spacing: 0) {
            TabHeader(title: "Settings", query: $query, showsNeptune: false)

            Form {
                if search.isEmpty {
                    sections
                } else {
                    searchResults(settings: settings, questions: questions)
                }
            }
            .settingsForm(theme)
            .overlay {
                if !search.isEmpty && settings.isEmpty && questions.isEmpty {
                    ContentUnavailableView.search(text: search.text)
                }
            }
        }
        .background(theme.background)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .task { await sync.bind(dependencies) }
        .navigationDestination(for: SettingsPage.self) { page in
            switch page {
            case .appearance:
                AppearanceSettingsScreen()
            case .tabs:
                TabSettingsScreen()
            case .downloads:
                DownloadSettingsScreen()
            case .sync:
                SyncSettingsScreen()
            case .streaming:
                StreamingSettingsScreen()
            case .account(let opensSignIn):
                AccountSettingsScreen(opensSignIn: opensSignIn)
            case .faq(let entry):
                SettingsFAQScreen(opening: entry)
            }
        }
    }

    @ViewBuilder
    private var sections: some View {
        Section {
            NavigationLink(value: SettingsPage.appearance) {
                LabeledContent {
                    Text(appearance.title)
                        .foregroundStyle(theme.secondary)
                } label: {
                    SettingsLabel("Appearance", symbol: "circle.lefthalf.filled")
                }
            }
            NavigationLink(value: SettingsPage.tabs) {
                SettingsLabel("Tabs", symbol: "rectangle.bottomthird.inset.filled")
            }
            NavigationLink(value: SettingsPage.streaming) {
                SettingsLabel("Streaming", symbol: "dot.radiowaves.left.and.right")
            }
            .accessibilityIdentifier("settings.streaming")
            NavigationLink(value: SettingsPage.downloads) {
                SettingsLabel("Downloads", symbol: "arrow.down.circle")
            }
            .accessibilityIdentifier("settings.downloads")
            NavigationLink(value: SettingsPage.sync) {
                LabeledContent {
                    if sync.attentionCount > 0 {
                        Text("\(sync.attentionCount)")
                            .foregroundStyle(theme.secondary)
                    }
                } label: {
                    SettingsLabel("Sync", symbol: "arrow.triangle.2.circlepath")
                }
            }
            .accessibilityIdentifier("settings.sync")
            NavigationLink(value: SettingsPage.account(opensSignIn: false)) {
                SettingsLabel("NeptoneD", symbol: "server.rack")
            }
        }
        .settingsRows(theme)

        Section {
            NavigationLink(value: SettingsPage.faq(nil)) {
                SettingsLabel("FAQ", symbol: "questionmark.circle")
            }
        }
        .settingsRows(theme)
    }

    @ViewBuilder
    private func searchResults(settings: [SettingMatch], questions: [FAQEntry]) -> some View {
        if !settings.isEmpty {
            Section("Settings") {
                ForEach(settings) { setting in
                    NavigationLink(value: setting.page) {
                        SettingsLabel(setting.title, symbol: setting.symbol, detail: setting.path)
                    }
                }
            }
            .settingsRows(theme)
        }

        if !questions.isEmpty {
            Section("FAQ") {
                ForEach(questions) { entry in
                    NavigationLink(value: SettingsPage.faq(entry)) {
                        SettingsLabel(entry.question, symbol: "questionmark.circle", detail: entry.topic.title)
                    }
                }
            }
            .settingsRows(theme)
        }
    }

    private func settingMatches(for search: SettingsSearch) -> [SettingMatch] {
        let matching = SettingMatch.catalog.filter {
            search.matches($0.title, $0.path, $0.keywords)
        }
        let titleMatches = matching.filter { search.matches($0.title) }
        return titleMatches + matching.filter { !search.matches($0.title) }
    }
}

private struct SettingMatch: Identifiable {
    let title: String
    let symbol: String
    let path: String
    let keywords: String
    let page: SettingsPage
    var id: ID { ID(title: title, page: page) }

    struct ID: Hashable {
        let title: String
        let page: SettingsPage
    }

    init(_ title: String, symbol: String, path: String, keywords: String, page: SettingsPage) {
        self.title = title
        self.symbol = symbol
        self.path = path
        self.keywords = keywords
        self.page = page
    }

    static let catalog = [
        SettingMatch("Appearance", symbol: "circle.lefthalf.filled", path: "Settings", keywords: "theme color mode display", page: .appearance),
        SettingMatch("Tabs", symbol: "rectangle.bottomthird.inset.filled", path: "Settings", keywords: "navigation tab bar hide show customize", page: .tabs),
        SettingMatch("Downloads", symbol: "arrow.down.circle", path: "Settings", keywords: "offline download storage space limit encrypted", page: .downloads),
        SettingMatch("Download over Cellular", symbol: "antenna.radiowaves.left.and.right", path: "Settings › Downloads", keywords: "wi-fi only wifi mobile data network music podcasts audiobooks", page: .downloads),
        SettingMatch("Storage Limit", symbol: "internaldrive", path: "Settings › Downloads", keywords: "space cap gigabytes disk", page: .downloads),
        SettingMatch("Download Quality", symbol: "dial.medium", path: "Settings › Downloads", keywords: "bitrate profile original high standard data saver cellular music podcasts audiobooks", page: .downloads),
        SettingMatch("Streaming", symbol: "dot.radiowaves.left.and.right", path: "Settings", keywords: "quality bitrate cellular mobile data wifi stream original", page: .streaming),
        SettingMatch("Stream on Cellular", symbol: "antenna.radiowaves.left.and.right", path: "Settings › Streaming", keywords: "mobile data network", page: .streaming),
        SettingMatch("Remove All Downloads", symbol: "trash", path: "Settings › Downloads", keywords: "storage space delete erase clear", page: .downloads),
        SettingMatch("Auto-Download New Episodes", symbol: "arrow.down.circle.dotted", path: "Settings › Downloads", keywords: "podcast show automatic follow", page: .downloads),
        SettingMatch("Device and Certificate", symbol: "iphone", path: "Settings › NeptoneD", keywords: "device name certificate expiry renew", page: .account(opensSignIn: false)),
        SettingMatch("Sync", symbol: "arrow.triangle.2.circlepath", path: "Settings", keywords: "conflict outbox retry discard offline server unreachable status", page: .sync),
        SettingMatch("NeptoneD", symbol: "server.rack", path: "Settings", keywords: "server account library libraries sign out device media ports", page: .account(opensSignIn: false)),
        SettingMatch("Sign in to NeptoneD", symbol: "qrcode.viewfinder", path: "Settings › NeptoneD", keywords: "connect server login enroll qr code scan paste add source", page: .account(opensSignIn: true)),
        SettingMatch("FAQ", symbol: "questionmark.circle", path: "Settings", keywords: "frequently asked questions help support", page: .faq(nil))
    ] + AppAppearance.allCases.map { appearance in
        SettingMatch(appearance.title, symbol: appearance.symbol, path: "Settings › Appearance", keywords: appearance.keywords, page: .appearance)
    } + MediaKind.allCases.map { tab in
        SettingMatch(tab.title, symbol: tab.icon, path: "Settings › Tabs", keywords: tab.tabSearchKeywords, page: .tabs)
    }
}

struct SettingsSearch {
    let text: String
    private let terms: [String]

    init(_ query: String) {
        text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    var isEmpty: Bool { terms.isEmpty }

    func matches(_ fields: String...) -> Bool {
        terms.allSatisfy { term in
            fields.contains { $0.localizedStandardContains(term) }
        }
    }
}

struct SettingsLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let symbol: String
    let detail: String?

    init(_ title: String, symbol: String, detail: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.detail = detail
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .foregroundStyle(theme.foreground)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(theme.secondary)
                }
            }
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(theme.accent)
        }
    }
}

struct SettingsPageSearchBar: View {
    let prompt: String
    @Binding var query: String

    var body: some View {
        PinnedSearchBar(prompt: prompt, query: $query)
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 8)
    }
}

extension View {
    func settingsForm(_ theme: NeptoneTheme) -> some View {
        formStyle(.grouped)
            .listSectionSpacing(.compact)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(theme.background)
            .tint(theme.accent)
    }

    func settingsRows(_ theme: NeptoneTheme) -> some View {
        listRowBackground(theme.surface)
            .listRowSeparatorTint(theme.border)
    }

    func settingsPage(_ title: String) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
    }
}

#Preview("Settings") {
    NavigationStack {
        SettingsScreen()
    }
}
