import SwiftUI

enum FAQTopic: String, CaseIterable, Identifiable {
    case server = "Your Server"
    case listening = "Listening"
    case customization = "Customization"

    var id: String { rawValue }
    var title: String { rawValue }

    static let entries: [FAQEntry] = [
        FAQEntry(
            topic: .server,
            question: "How do I sign in?",
            answer: "On your MediaVault server, create a sign-in code for this iPhone. Then open Settings › MediaVault › Sign into MediaVault and scan the QR code, or paste the code. Check that the fingerprint matches the one your server shows, then tap Sign In.",
            keywords: "connect server setup login enroll qr code scan paste add source"
        ),
        FAQEntry(
            topic: .server,
            question: "Which servers does Neptone work with?",
            answer: "Neptone plays from MediaVault, a server you run yourself. MediaVault serves your music, podcasts and audiobooks, so Neptone connects only to MediaVault, not to other media servers directly.",
            keywords: "self hosted providers navidrome subsonic jellyfin audiobookshelf plex third party sources"
        ),
        FAQEntry(
            topic: .server,
            question: "How do I add podcasts?",
            answer: "In Podcasts, search for a show by name, open it, then tap Follow. Discover Podcasts uses the Apple Podcasts directory. Shows you follow from Discover Podcasts are saved on this device.",
            keywords: "podcast index discovery discover rss feed subscribe search directory find shows"
        ),
        FAQEntry(
            topic: .server,
            question: "Can I listen offline?",
            answer: "Yes. Touch and hold a song, or the Play button on an episode or audiobook, and choose Download. Manage downloads in Settings › Downloads. Downloads are encrypted on this iPhone and stay playable however long you are offline. They are erased if you sign out or the server removes this iPhone.",
            keywords: "download offline airplane storage wifi cellular encrypted expire"
        ),
        FAQEntry(
            topic: .server,
            question: "What happens when I sign out?",
            answer: "Signing out removes the server’s library, your downloads and this iPhone’s sign-in. Your listening history stays on the server, so it comes back when you sign in again.",
            keywords: "delete remove reset sign out revoke device erase"
        ),
        FAQEntry(
            topic: .listening,
            question: "How do I open Now Playing?",
            answer: "Tap the mini player above the tab bar to open Now Playing. The mini player appears when something is playing or queued.",
            keywords: "miniplayer current song controls playback player music audiobook podcast"
        ),
        FAQEntry(
            topic: .listening,
            question: "Where can I find my queue?",
            answer: "Open Now Playing from the mini player, then tap the queue button to see what’s up next.",
            keywords: "up next upcoming playback track songs episodes list playlist"
        ),
        FAQEntry(
            topic: .listening,
            question: "Where can I find Neptune?",
            answer: "Tap Neptune’s portrait at the top of Music, Podcasts, or Audiobooks. If you’ve hidden all three listening tabs, turn one back on in Settings › Tabs.",
            keywords: "neptune assistant companion cabin mascot chat recommendations"
        ),
        FAQEntry(
            topic: .customization,
            question: "Can I hide a listening tab?",
            answer: "Open Settings › Tabs and switch off Music, Podcasts, or Audiobooks to hide that tab. You can turn any of them back on here.",
            keywords: "customize disable enable navigation tab bar toggle"
        ),
        FAQEntry(
            topic: .customization,
            question: "How do I switch between light and dark?",
            answer: "Open Settings › Appearance. Choose Lamplight for the light appearance, Observatory for the dark appearance, or System to follow the setting on your iPhone.",
            keywords: "theme night mode colors display automatic"
        )
    ]

    static func matches(_ search: SettingsSearch) -> [FAQEntry] {
        let matching = entries.filter { search.matches($0.question, $0.answer, $0.keywords) }
        let questionMatches = matching.filter { search.matches($0.question) }
        return questionMatches + matching.filter { !questionMatches.contains($0) }
    }
}

struct FAQEntry: Identifiable, Hashable {
    let topic: FAQTopic
    let question: String
    let answer: String
    let keywords: String

    var id: String { question }
}

struct SettingsFAQScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""
    @State private var expanded: FAQEntry?
    private let opening: FAQEntry?

    init(opening: FAQEntry? = nil) {
        self.opening = opening
        _expanded = State(initialValue: opening)
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let search = SettingsSearch(query)
        let entries = search.isEmpty ? FAQTopic.entries : FAQTopic.matches(search)

        VStack(spacing: 0) {
            SettingsPageSearchBar(prompt: "Search FAQ", query: $query)

            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if entries.isEmpty {
                            ContentUnavailableView.search(text: search.text)
                        } else {
                            ForEach(FAQTopic.allCases) { topic in
                                let questions = entries.filter { $0.topic == topic }
                                if !questions.isEmpty {
                                    topicSection(topic, questions: questions, theme: theme)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .task {
                    if let opening {
                        reader.scrollTo(opening.id, anchor: .top)
                    }
                }
            }
        }
        .background(theme.background)
        .settingsPage("FAQ")
        .onChange(of: query) { _, _ in
            expanded = nil
        }
    }

    private func topicSection(_ topic: FAQTopic, questions: [FAQEntry], theme: NeptoneTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(topic.title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(theme.secondary)
                .padding(.horizontal, 16)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                ForEach(questions) { entry in
                    if entry != questions.first {
                        Divider()
                            .overlay(theme.border)
                            .padding(.leading, 16)
                    }
                    SettingsFAQRow(entry: entry, expanded: $expanded, theme: theme)
                        .id(entry.id)
                }
            }
            .background(theme.surface, in: .rect(cornerRadius: 18))
        }
    }
}

private struct SettingsFAQRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entry: FAQEntry
    @Binding var expanded: FAQEntry?
    let theme: NeptoneTheme

    private var isExpanded: Bool { entry == expanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
                    expanded = isExpanded ? nil : entry
                }
            } label: {
                HStack(spacing: 12) {
                    Text(entry.question)
                        .font(.body.weight(.medium))
                        .foregroundStyle(theme.foreground)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.accent)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Hides the answer" : "Shows the answer")

            Text(entry.answer)
                .font(.subheadline)
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(height: isExpanded ? nil : 0, alignment: .top)
                .clipped()
                .opacity(isExpanded ? 1 : 0)
                .accessibilityHidden(!isExpanded)
        }
    }
}

#Preview("FAQ") {
    NavigationStack {
        SettingsFAQScreen()
    }
}
