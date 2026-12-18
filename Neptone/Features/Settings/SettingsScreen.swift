import SwiftUI

/// The server's name and the sign-in prompt, written once so every page says them the same way.
enum SettingsCopy {
    static let server = "MediaVault"
    static let signIn = "Sign into MediaVault"
    static let signingIn = "Signing into MediaVault…"

    /// `server` is the real server name from the account, shown as received.
    static func signedInto(_ server: String) -> String { "Signed into \(server)" }
}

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
    @State private var query = ""
    @State private var sync = SyncModel()

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        let search = SettingsSearch(query)
        let settings = search.isEmpty ? [] : settingMatches(for: search)
        let questions = search.isEmpty ? [] : FAQTopic.matches(search)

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
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Settings and FAQ")
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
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

    /// One row per group, each opening its own page, so the list reads at a glance.
    /// Grouped by purpose as in PowerJack: how the app plays and looks, then your server
    /// and data, then help.
    @ViewBuilder
    private var sections: some View {
        Section {
            NavigationLink(value: SettingsPage.streaming) {
                SettingsLabel("Streaming", symbol: "dot.radiowaves.left.and.right")
            }
            .accessibilityIdentifier("settings.streaming")
            NavigationLink(value: SettingsPage.downloads) {
                SettingsLabel("Downloads", symbol: "arrow.down.circle")
            }
            .accessibilityIdentifier("settings.downloads")
            NavigationLink(value: SettingsPage.appearance) {
                SettingsLabel("Appearance", symbol: "circle.lefthalf.filled")
            }
            NavigationLink(value: SettingsPage.tabs) {
                SettingsLabel("Tabs", symbol: "rectangle.bottomthird.inset.filled")
            }
        }
        .settingsRows(theme)

        Section {
            NavigationLink(value: SettingsPage.account(opensSignIn: false)) {
                SettingsLabel(SettingsCopy.server, symbol: "server.rack")
            }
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

struct SettingMatch: Identifiable {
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

    /// In the order the rows appear on the Settings pages, so results read in page order.
    static let catalog: [SettingMatch] = playbackRows + appearanceRows + tabRows + serverRows

    private static let playbackRows: [SettingMatch] = [
        SettingMatch("Streaming", symbol: "dot.radiowaves.left.and.right", path: "Settings", keywords: "quality bitrate cellular mobile data wifi stream original", page: .streaming),
        SettingMatch("Stream on Cellular", symbol: "antenna.radiowaves.left.and.right", path: "Settings › Streaming", keywords: "mobile data network", page: .streaming),
        SettingMatch("Downloads", symbol: "arrow.down.circle", path: "Settings", keywords: "offline download storage space limit encrypted", page: .downloads),
        SettingMatch("Storage Limit", symbol: "internaldrive", path: "Settings › Downloads", keywords: "space cap gigabytes disk", page: .downloads),
        SettingMatch("Download Quality", symbol: "dial.medium", path: "Settings › Downloads", keywords: "bitrate profile original high standard data saver cellular music podcasts audiobooks", page: .downloads),
        SettingMatch("Download over Cellular", symbol: "antenna.radiowaves.left.and.right", path: "Settings › Downloads", keywords: "wi-fi only wifi mobile data network music podcasts audiobooks", page: .downloads),
        SettingMatch("Auto-Download New Episodes", symbol: "arrow.down.circle.dotted", path: "Settings › Downloads", keywords: "podcast show automatic follow", page: .downloads),
        SettingMatch("Remove All Downloads", symbol: "trash", path: "Settings › Downloads", keywords: "storage space delete erase clear", page: .downloads),
    ]

    private static let appearanceRows: [SettingMatch] = [
        SettingMatch("Appearance", symbol: "circle.lefthalf.filled", path: "Settings", keywords: "theme color mode display", page: .appearance),
    ] + AppAppearance.allCases.map { appearance in
        SettingMatch(appearance.title, symbol: appearance.symbol, path: "Settings › Appearance", keywords: appearance.keywords, page: .appearance)
    }

    private static let tabRows: [SettingMatch] = [
        SettingMatch("Tabs", symbol: "rectangle.bottomthird.inset.filled", path: "Settings", keywords: "navigation tab bar hide show customize", page: .tabs),
    ] + MediaKind.allCases.map { tab in
        SettingMatch(tab.title, symbol: tab.icon, path: "Settings › Tabs", keywords: tab.tabSearchKeywords, page: .tabs)
    }

    private static let serverRows: [SettingMatch] = [
        SettingMatch(SettingsCopy.server, symbol: "server.rack", path: "Settings", keywords: "mediavault neptoned server account library libraries sign out device", page: .account(opensSignIn: false)),
        SettingMatch(SettingsCopy.signIn, symbol: "qrcode.viewfinder", path: "Settings › \(SettingsCopy.server)", keywords: "mediavault neptoned connect server login enroll qr code scan paste add source", page: .account(opensSignIn: true)),
        SettingMatch("Device and Certificate", symbol: "iphone", path: "Settings › \(SettingsCopy.server)", keywords: "mediavault neptoned device name certificate expiry renew", page: .account(opensSignIn: false)),
        SettingMatch("Sync", symbol: "arrow.triangle.2.circlepath", path: "Settings", keywords: "conflict outbox retry discard offline server unreachable status", page: .sync),
        SettingMatch("FAQ", symbol: "questionmark.circle", path: "Settings", keywords: "frequently asked questions help support", page: .faq(nil)),
    ]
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

/// A settings row: its name and, on the pages inside Settings, a short line underneath saying
/// what it does, so the page explains itself without reading the footers.
struct SettingsLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let symbol: String
    let detail: String?
    /// `.destructive` shows the title and icon in red, as a destructive button would.
    let role: ButtonRole?

    init(_ title: String, symbol: String, detail: String? = nil, role: ButtonRole? = nil) {
        self.title = title
        self.symbol = symbol
        self.detail = detail
        self.role = role
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let destructive = role == .destructive

        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(destructive ? Color.red : theme.foreground)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(theme.secondary)
                }
            }
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(destructive ? Color.red : theme.accent)
        }
    }
}

extension View {
    /// Default grouped form spacing, as in PowerJack and Wind Run.
    func settingsForm(_ theme: NeptoneTheme) -> some View {
        formStyle(.grouped)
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
