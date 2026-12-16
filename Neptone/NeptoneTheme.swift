import SwiftUI

struct NeptoneTheme {
    private let dark: Bool

    init(_ colorScheme: ColorScheme) {
        dark = colorScheme == .dark
    }

    var background: Color { color(light: 0xF5EEE3, dark: 0x25232E) }
    var surface: Color { color(light: 0xFFFAF1, dark: 0x35313F) }
    var foreground: Color { color(light: 0x352C29, dark: 0xF5EBDD) }
    var secondary: Color { color(light: 0x62564B, dark: 0xCCC0B3) }
    var accent: Color { color(light: 0x904A38, dark: 0xEDB88E) }
    var onAccent: Color { color(light: 0xFFFAF1, dark: 0x2A231F) }
    var border: Color { color(light: 0xEADBCC, dark: 0x4C4453) }
    var track: Color { color(light: 0xA1A188, dark: 0xB0B39B) }
    var icon: Color { color(light: 0x73765F, dark: 0xC1C2A5) }

    private func color(light: UInt32, dark: UInt32) -> Color {
        let rgb = self.dark ? dark : light
        return Color(
            red: Double((rgb >> 16) & 255) / 255,
            green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255
        )
    }
}

struct ScreenTitle: View {
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric private var size: Double
    let title: String

    init(_ title: String, pointSize: Double = 46) {
        self.title = title
        _size = ScaledMetric(wrappedValue: pointSize, relativeTo: .largeTitle)
    }

    var body: some View {
        Text(title)
            .font(.system(size: size, weight: .bold, design: .serif))
            .foregroundStyle(NeptoneTheme(colorScheme).foreground)
            .accessibilityAddTraits(.isHeader)
    }
}

struct SectionTitle: View {
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric private var size: Double
    let title: String

    init(_ title: String, pointSize: Double = 24) {
        self.title = title
        _size = ScaledMetric(wrappedValue: pointSize, relativeTo: .title2)
    }

    var body: some View {
        Text(title)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(NeptoneTheme(colorScheme).foreground)
            .accessibilityAddTraits(.isHeader)
    }
}

struct Artwork: View {
    private enum Source: Equatable {
        case asset(String)
        case content(ArtworkRef)
        case publicPodcast(URL?)
    }

    @Environment(\.artworkResolver) private var resolver
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedImage: UIImage?
    private let source: Source

    /// Bundled interface artwork, such as Neptune's portrait.
    init(_ name: String) {
        source = .asset(name)
    }

    /// Library artwork addressed by content hash.
    init(_ ref: ArtworkRef) {
        source = .content(ref)
    }

    init(podcastURL: URL?) {
        source = .publicPodcast(podcastURL)
    }

    var body: some View {
        GeometryReader { geometry in
            image
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
        }
        .accessibilityHidden(true)
        .task(id: source) {
            guard case .content(let ref) = source, resolver.bundledAssetName(for: ref) == nil else { return }
            loadedImage = await resolver.cachedImageData(for: ref).flatMap(UIImage.init(data:))
        }
    }

    @ViewBuilder
    private var image: some View {
        switch source {
        case .asset(let name):
            Image(decorative: name).resizable().scaledToFill()
        case .publicPodcast(let url):
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    let theme = NeptoneTheme(colorScheme)
                    theme.surface.overlay {
                        Image(systemName: "mic")
                            .foregroundStyle(theme.icon)
                    }
                }
            }
        case .content(let ref):
            if let name = resolver.bundledAssetName(for: ref) {
                Image(decorative: name).resizable().scaledToFill()
            } else if let loadedImage {
                Image(uiImage: loadedImage).resizable().scaledToFill()
            } else {
                let theme = NeptoneTheme(colorScheme)
                theme.surface.overlay {
                    Image(systemName: "music.note")
                        .font(.title2)
                        .foregroundStyle(theme.icon)
                }
            }
        }
    }
}
