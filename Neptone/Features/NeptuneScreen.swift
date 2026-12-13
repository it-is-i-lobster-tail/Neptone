import SwiftUI

enum NeptuneRoute: Hashable {
    case ask
    case radio
    case mix
    case discover
    case lanternRadio

    var title: String {
        switch self {
        case .ask: "Ask Neptune"
        case .radio: "Neptune Radio"
        case .mix: "Neptune Mix"
        case .discover: "Discover with Neptune"
        case .lanternRadio: "Lantern Radio"
        }
    }

    var icon: String {
        switch self {
        case .ask: "bubble.left"
        case .radio: "radio"
        case .mix: "square.stack.3d.up"
        case .discover: "safari"
        case .lanternRadio: "music.note.list"
        }
    }
}

/// Neptune's hand-picked suggestions, resolved against whatever the repositories serve.
/// Ids that aren't in the library are skipped.
enum NeptuneCurations {
    static let nightSky = [MediaRef(.podcasts, "ep_star-map"), MediaRef(.podcasts, "ep_moss-and-moonlight")]
    static let tonight = [MediaRef(.audiobooks, MockCatalog.nightOrchardID), MediaRef(.audiobooks, MockCatalog.glassGardenID)]
    static let acoustic = [MediaRef(.music, "tr_river-road"), MediaRef(.music, "tr_blue-hour")]
    static let mix = [MediaRef(.audiobooks, MockCatalog.glassGardenID), MediaRef(.podcasts, "ep_weather-station"), MediaRef(.music, "tr_blue-hour")]
    static let discoverMusic = [MediaRef(.music, "tr_ember-song"), MediaRef(.music, "tr_small-hours")]
    static let lanternRadioPlaylistID = MockCatalog.lanternRadioPlaylistID

    static func resolve(_ refs: [MediaRef], in library: [MediaItem]) -> [MediaItem] {
        refs.compactMap { ref in library.first { $0.ref == ref } }
    }
}

struct NeptuneScreen: View {
    @Environment(\.colorScheme) private var colorScheme

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                ScreenTitle("Neptune")
                    .padding(.horizontal, 9)

                Rectangle()
                    .fill(theme.surface)
                    .aspectRatio(1.36, contentMode: .fit)
                    .overlay { Artwork("NeptuneCabin") }
                    .clipShape(.rect(cornerRadius: 23))
                    .accessibilityHidden(true)

                VStack(spacing: 7) {
                    NeptuneLink(route: .ask)
                        .padding(.bottom, 17)
                    NeptuneLink(route: .radio)
                    NeptuneLink(route: .mix)
                    NeptuneLink(route: .discover)
                }
                .padding(.horizontal, 5)
            }
            .padding(.horizontal, 11)
            .padding(.top, 10)
            .padding(.bottom, 18)
            .frame(maxWidth: 650)
            .frame(maxWidth: .infinity)
        }
        .background(theme.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
    }
}

private struct NeptuneLink: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title2) private var iconWidth = 44.0

    let route: NeptuneRoute

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        NavigationLink(value: route) {
            HStack(spacing: 11) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: route.icon)
                        .font(.title.weight(.regular))
                        .foregroundStyle(theme.icon)
                        .frame(width: iconWidth)
                        .accessibilityHidden(true)
                }

                Text(route.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.foreground)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 2)

                if !dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.foreground)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 66)
            .contentShape(.rect)
            .listeningSurface(radius: 16, theme: theme)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("neptune.\(String(describing: route))")
    }
}

struct NeptuneDestinationScreen: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme

    let route: NeptuneRoute

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 19) {
                ScreenTitle(route.title)

                if session.neptuneUnavailable {
                    ListeningEmptyState(
                        "Neptune is unavailable",
                        systemImage: "safari",
                        message: "You can still listen to music, podcasts, and audiobooks from your library."
                    )
                } else {
                    content
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: 650)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(theme.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
    }

    @ViewBuilder
    private var content: some View {
        switch route {
        case .ask:
            AskNeptuneContent()
        case .radio:
            NeptuneRadioContent()
        case .mix:
            NeptuneMixContent()
        case .discover:
            DiscoverNeptuneContent()
        case .lanternRadio:
            LanternRadioContent()
        }
    }
}

private struct AskNeptuneContent: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isEditing: Bool
    @State private var question = ""
    @State private var answer: NeptuneAnswer?

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }
    private var searchTerm: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("What would you like to hear?", text: $question, axis: .vertical)
                    .font(.body)
                    .foregroundStyle(theme.foreground)
                    .tint(theme.accent)
                    .lineLimit(2...4)
                    .focused($isEditing)
                    .padding(14)
                    .listeningSurface(radius: 15, theme: theme)
                    .accessibilityLabel("Ask Neptune a question")
                    .accessibilityIdentifier("neptune.question")

                ListeningActionButton("Ask Neptune", icon: "arrow.up") {
                    submit(searchTerm)
                }
                .disabled(searchTerm.isEmpty)
                .opacity(searchTerm.isEmpty ? 0.65 : 1)
            }

            if let answer {
                response(for: answer)
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionTitle("Try asking")

                ForEach(NeptuneAnswer.Prompt.allCases) { prompt in
                    Button {
                        question = prompt.rawValue
                        submit(prompt.rawValue)
                    } label: {
                        HStack(spacing: 12) {
                            Text(prompt.rawValue)
                                .foregroundStyle(theme.foreground)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.left")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(theme.icon)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(minHeight: 48)
                        .contentShape(.rect)
                        .listeningSurface(radius: 14, theme: theme)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func response(for answer: NeptuneAnswer) -> some View {
        let collections = Dictionary(grouping: answer.items, by: \.kind)

        return LazyVStack(alignment: .leading, spacing: 9) {
            SectionTitle("Neptune suggests")

            Text(answer.message)
                .font(.body)
                .foregroundStyle(theme.secondary)

            ForEach(answer.items) { item in
                NeptuneMediaLink(item: item, collection: collections[item.kind, default: []])
            }

            if answer.offersMix {
                NeptuneMixLink()
            }
        }
        .accessibilityIdentifier("neptune.answer")
    }

    private func submit(_ question: String) {
        answer = NeptuneAnswer(question: question, library: session.library)
        isEditing = false
    }
}

private struct NeptuneAnswer {
    enum Prompt: String, CaseIterable, Identifiable {
        case folk = "Find a folk mix"
        case stars = "Play a podcast about the night sky"
        case story = "Find me an audiobook for tonight"

        var id: Self { self }
    }

    let message: String
    let items: [MediaItem]
    var offersMix = false

    init(question: String, library: [MediaItem]) {
        let exactMatches = library.filter {
            $0.title.localizedStandardContains(question) || $0.subtitle.localizedStandardContains(question)
        }
        let matches: ([String]) -> Bool = { terms in
            terms.contains { question.localizedStandardContains($0) }
        }

        if !exactMatches.isEmpty {
            message = "I found these in the catalog."
            items = exactMatches
        } else if matches(["folk", "mix", "lantern"]) {
            message = "Lantern Radio brings together acoustic folk from Juniper & Ash and Lark & Lantern."
            items = []
            offersMix = true
        } else if matches(["podcast", "sky", "stars", "episode", "space"]) {
            message = "Start with How to Read a Star Map, then follow the trail into the night with Moss and Moonlight."
            items = NeptuneCurations.resolve(NeptuneCurations.nightSky, in: library)
        } else if matches(["audiobook", "book", "story", "novel", "read"]) {
            message = "Try The Night Orchard for a slow-burning mystery, or The Keeper of the Glass Garden for a quiet fantasy."
            items = NeptuneCurations.resolve(NeptuneCurations.tonight, in: library)
        } else if matches(["music", "song", "track", "acoustic"]) {
            message = "Try River Road for acoustic folk, or settle in with Blue Hour."
            items = NeptuneCurations.resolve(NeptuneCurations.acoustic, in: library)
        } else {
            message = "I couldn’t find a match. Try another title or ask for music, a podcast, or an audiobook."
            items = []
        }
    }
}

private struct NeptuneRadioContent: View {
    @Environment(ListeningSession.self) private var session
    @State private var kind: MediaKind = .music

    private var stationTitle: String { kind == .music ? "Music Radio" : "Podcast Radio" }

    var body: some View {
        let station = session.library.filter { $0.kind == kind }

        LazyVStack(alignment: .leading, spacing: 16) {
            Picker("Radio station", selection: $kind) {
                Text("Music").tag(MediaKind.music)
                Text("Podcasts").tag(MediaKind.podcasts)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("neptune.radioStation")

            if let first = station.first {
                ListeningActionButton("Play \(stationTitle)", icon: "play.fill") {
                    session.play(first, queue: station, queueKind: kind)
                }

                SectionTitle("On this station")

                LazyVStack(spacing: 8) {
                    ForEach(station) { item in
                        NeptuneMediaLink(item: item, collection: station, queueKind: kind)
                    }
                }
            } else {
                ListeningEmptyState("This station is empty", systemImage: "radio")
            }
        }
    }
}

private struct NeptuneMixContent: View {
    @Environment(ListeningSession.self) private var session

    var body: some View {
        let recommendations = NeptuneCurations.resolve(NeptuneCurations.mix, in: session.library)

        VStack(alignment: .leading, spacing: 22) {
            NeptuneMixLink()

            VStack(alignment: .leading, spacing: 9) {
                SectionTitle("More to try")

                ForEach(recommendations) { item in
                    NeptuneMediaLink(item: item, collection: [item])
                }
            }
        }
    }
}

struct NeptuneMixLink: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var artworkSize: CGFloat = 63

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        NavigationLink(value: NeptuneRoute.lanternRadio) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))

            layout {
                MediaCover(name: "NeptunePortrait", radius: 10)
                    .frame(width: artworkSize, height: artworkSize)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Lantern Radio")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(theme.foreground)
                    Text("A folk mix")
                        .font(.subheadline)
                        .foregroundStyle(theme.secondary)
                }
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(theme.icon)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .padding(.trailing, 7)
            .contentShape(.rect)
            .listeningSurface(radius: 16, theme: theme)
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
    }
}

private struct LanternRadioContent: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }
    private var tracks: [MediaItem] {
        session.playlists.first { $0.id == NeptuneCurations.lanternRadioPlaylistID }?.items ?? []
    }

    var body: some View {
        let tracks = tracks

        VStack(alignment: .leading, spacing: 16) {
            MediaCover(name: "NeptunePortrait", radius: 23)
                .frame(maxWidth: 295)
                .frame(maxWidth: .infinity)

            Text("A folk mix")
                .font(.title3)
                .foregroundStyle(theme.secondary)

            if let first = tracks.first {
                ListeningActionButton("Play mix", icon: "play.fill") {
                    session.play(first, queue: tracks, queueKind: .music)
                }

                SectionTitle("In this mix")

                VStack(spacing: 8) {
                    ForEach(tracks) { item in
                        NeptuneMediaLink(item: item, collection: tracks, queueKind: .music)
                    }
                }
            } else {
                ListeningEmptyState("This mix is empty", systemImage: "music.note.list")
            }
        }
    }
}

private struct DiscoverNeptuneContent: View {
    @Environment(ListeningSession.self) private var session

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            collection("Audiobooks", items: NeptuneCurations.resolve(NeptuneCurations.tonight, in: session.library))
            collection("Podcasts", items: NeptuneCurations.resolve(NeptuneCurations.nightSky, in: session.library))
            collection("Music", items: NeptuneCurations.resolve(NeptuneCurations.discoverMusic, in: session.library))
        }
    }

    @ViewBuilder
    private func collection(_ title: String, items: [MediaItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(title)

                ForEach(items) { item in
                    NeptuneMediaLink(item: item, collection: items)
                }
            }
        }
    }
}

private struct NeptuneMediaLink: View {
    let item: MediaItem
    let collection: [MediaItem]
    var queueKind: MediaKind? = nil

    var body: some View {
        if item.kind == .music {
            SongButton(item: item, queueKind: queueKind) {
                collection
            } label: { isPlaying in
                MediaRow(item: item, trailingIcon: isPlaying ? "speaker.wave.2.fill" : nil)
            }
        } else {
            NavigationLink {
                MediaDetailScreen(item: item, collection: collection, queueKind: queueKind)
            } label: {
                MediaRow(item: item)
            }
            .buttonStyle(.plain)
        }
    }
}
