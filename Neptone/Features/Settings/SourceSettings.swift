import SwiftUI

enum PreviewSourceProvider: String, CaseIterable, Identifiable, Hashable {
    case navidrome
    case jellyfin
    case audiobookshelf
    case rss
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .navidrome: "Navidrome / OpenSubsonic"
        case .jellyfin: "Jellyfin"
        case .audiobookshelf: "Audiobookshelf"
        case .rss: "Direct RSS"
        case .local: "Local Files"
        }
    }

    var summary: String {
        switch self {
        case .navidrome: "An OpenSubsonic music library"
        case .jellyfin: "A Jellyfin audio library"
        case .audiobookshelf: "An audiobook and podcast library"
        case .rss: "An individual podcast feed"
        case .local: "Audio from a folder on your iPhone"
        }
    }

    var symbol: String {
        switch self {
        case .navidrome: "music.note"
        case .jellyfin: "play.rectangle"
        case .audiobookshelf: "books.vertical"
        case .rss: "dot.radiowaves.up.forward"
        case .local: "folder"
        }
    }

    var keywords: String {
        "add source \(summary) \(fieldTitle) " + searchAliases
    }

    private var searchAliases: String {
        switch self {
        case .navidrome: "open subsonic server music albums"
        case .jellyfin: "server self hosted media"
        case .audiobookshelf: "audio book shelf audiobooks podcasts server"
        case .rss: "subscribe podcast feed url xml"
        case .local: "offline files folder device import mp3 m4a"
        }
    }

    var defaultName: String {
        switch self {
        case .navidrome: "Demo Music"
        case .jellyfin: "Demo Jellyfin"
        case .audiobookshelf: "Demo Bookshelf"
        case .rss: "Demo Podcast"
        case .local: "Demo Files"
        }
    }

    var exampleDetails: String {
        switch self {
        case .navidrome: "https://music.example.com"
        case .jellyfin: "https://jellyfin.example.com"
        case .audiobookshelf: "https://books.example.com"
        case .rss: "https://podcast.example.com/feed.xml"
        case .local: "Demo Audio"
        }
    }

    var fieldTitle: String {
        switch self {
        case .navidrome, .jellyfin, .audiobookshelf: "Server URL"
        case .rss: "Feed URL"
        case .local: "Folder Name"
        }
    }

    var usesURL: Bool { self != .local }

    func accepts(_ details: String) -> Bool {
        guard usesURL else { return !details.isEmpty }
        guard let components = URLComponents(string: details),
              let scheme = components.scheme?.lowercased(),
              let host = components.host else { return false }
        return ["http", "https"].contains(scheme)
            && !host.isEmpty
            && !host.contains(where: \.isWhitespace)
            && components.user == nil
            && components.password == nil
    }
}

struct PreviewSource: Identifiable, Hashable {
    let id = UUID()
    let provider: PreviewSourceProvider
    let name: String
    let details: String
}

enum SettingsSourceFlow: Identifiable, Hashable {
    case choose
    case configure(PreviewSourceProvider)

    var id: Self { self }
}

struct SourcesSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var sources: [PreviewSource]
    @State private var sourceFlow: SettingsSourceFlow?
    @State private var query = ""

    init(sources: Binding<[PreviewSource]>, opening: SettingsSourceFlow?) {
        _sources = sources
        _sourceFlow = State(initialValue: opening)
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let search = SettingsSearch(query)
        let shownSources = sources.filter { search.matches($0.name, $0.provider.title, $0.details) }
        let providers = search.isEmpty ? [] : matchingProviders(search)
        let showsAddSource = search.isEmpty || search.matches("Add Source", "new demo source setup")

        VStack(spacing: 0) {
            SettingsPageSearchBar(prompt: "Search Sources", query: $query)

            Form {
                if showsAddSource {
                    Section {
                        Button {
                            sourceFlow = .choose
                        } label: {
                            SettingsLabel("Add Source", symbol: "plus.circle")
                        }
                    } footer: {
                        if sources.isEmpty && search.isEmpty {
                            Text("Try adding a demo source. Demo sources reset when you close the app.")
                                .foregroundStyle(theme.secondary)
                        }
                    }
                    .settingsRows(theme)
                }

                if !shownSources.isEmpty {
                    Section {
                        ForEach(shownSources) { source in
                            NavigationLink(value: SettingsPage.source(source)) {
                                SettingsLabel(source.name, symbol: source.provider.symbol, detail: source.provider.title)
                            }
                        }
                    } header: {
                        Text("Demo Sources")
                    } footer: {
                        Text("Demo sources reset when you close the app.")
                            .foregroundStyle(theme.secondary)
                    }
                    .settingsRows(theme)
                }

                if !providers.isEmpty {
                    Section("Source Types") {
                        ForEach(providers) { provider in
                            Button {
                                sourceFlow = .configure(provider)
                            } label: {
                                SettingsLabel(provider.title, symbol: provider.symbol, detail: provider.summary)
                            }
                        }
                    }
                    .settingsRows(theme)
                }
            }
            .settingsForm(theme)
            .overlay {
                if !showsAddSource && shownSources.isEmpty && providers.isEmpty {
                    ContentUnavailableView.search(text: search.text)
                }
            }
        }
        .background(theme.background)
        .settingsPage("Sources")
        .sheet(item: $sourceFlow) { flow in
            SourceSetupSheet(flow: flow, sources: $sources)
        }
    }
}

private struct SourceSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let flow: SettingsSourceFlow
    @Binding var sources: [PreviewSource]
    @State private var query = ""

    var body: some View {
        NavigationStack {
            Group {
                switch flow {
                case .choose:
                    providerPicker
                case .configure(let provider):
                    editor(for: provider)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        dismiss()
                    }
                }
            }
            .navigationDestination(for: PreviewSourceProvider.self) { provider in
                editor(for: provider)
            }
        }
    }

    private var providerPicker: some View {
        let theme = NeptoneTheme(colorScheme)
        let search = SettingsSearch(query)
        let providers = matchingProviders(search)

        return VStack(spacing: 0) {
            SettingsPageSearchBar(prompt: "Search Source Types", query: $query)

            Form {
                if !providers.isEmpty {
                    Section {
                        ForEach(providers) { provider in
                            NavigationLink(value: provider) {
                                SettingsLabel(provider.title, symbol: provider.symbol, detail: provider.summary)
                            }
                        }
                    } header: {
                        Text("Source Type")
                    } footer: {
                        Text("Use sample details to try setting up a source.")
                            .foregroundStyle(theme.secondary)
                    }
                    .settingsRows(theme)
                }
            }
            .settingsForm(theme)
            .overlay {
                if providers.isEmpty {
                    ContentUnavailableView.search(text: search.text)
                }
            }
        }
        .background(theme.background)
        .settingsPage("Add Source")
    }

    private func editor(for provider: PreviewSourceProvider) -> some View {
        SourceEditorScreen(provider: provider) { source in
            sources.append(source)
            dismiss()
        }
    }
}

private func matchingProviders(_ search: SettingsSearch) -> [PreviewSourceProvider] {
    PreviewSourceProvider.allCases.filter { search.matches($0.title, $0.keywords) }
}

private struct SourceEditorScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    let provider: PreviewSourceProvider
    let add: (PreviewSource) -> Void

    @State private var name: String
    @State private var details: String

    init(provider: PreviewSourceProvider, add: @escaping (PreviewSource) -> Void) {
        self.provider = provider
        self.add = add
        _name = State(initialValue: provider.defaultName)
        _details = State(initialValue: provider.exampleDetails)
    }

    private var sourceName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var sourceDetails: String { details.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { !sourceName.isEmpty && provider.accepts(sourceDetails) }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            Section {
                TextField("Source Name", text: $name, prompt: Text(provider.defaultName))
            } header: {
                Text("Name")
            }
            .settingsRows(theme)

            Section {
                TextField(provider.fieldTitle, text: $details, prompt: Text(provider.exampleDetails))
                    .keyboardType(provider.usesURL ? .URL : .default)
                    .textInputAutocapitalization(provider.usesURL ? .never : .words)
                    .autocorrectionDisabled(provider.usesURL)
            } header: {
                Text(provider.fieldTitle)
            } footer: {
                if provider.accepts(sourceDetails) {
                    Text("Use example information for this demo.")
                        .foregroundStyle(theme.secondary)
                } else {
                    Text(provider.usesURL ? "Enter an HTTP or HTTPS URL without credentials." : "Enter a sample folder name.")
                        .foregroundStyle(theme.secondary)
                }
            }
            .settingsRows(theme)

            Section {
                Button("Add Demo Source", systemImage: "plus.circle") {
                    guard canAdd else { return }
                    add(PreviewSource(provider: provider, name: sourceName, details: sourceDetails))
                }
                .disabled(!canAdd)
            }
            .settingsRows(theme)
        }
        .settingsForm(theme)
        .settingsPage(provider.title)
    }
}

struct SourceDetailsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    let source: PreviewSource
    @Binding var sources: [PreviewSource]

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            Section("Demo Source") {
                LabeledContent("Provider", value: source.provider.title)
                LabeledContent(source.provider.fieldTitle, value: source.details)
            }
            .settingsRows(theme)

            Section {
                Button("Remove Demo Source", systemImage: "trash", role: .destructive) {
                    sources.removeAll { $0.id == source.id }
                    dismiss()
                }
            }
            .settingsRows(theme)
        }
        .settingsForm(theme)
        .settingsPage(source.name)
    }
}
