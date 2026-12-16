import SwiftUI

struct MediaByline: View {
    @Environment(\.colorScheme) private var colorScheme

    let item: MediaItem

    private var supplementalText: String? {
        if item.kind == .music, let album = item.collectionTitle {
            return album
        }
        guard !item.subtitle.isEmpty, item.subtitle != item.creator else { return nil }
        let prefix = "\(item.creator) · "
        return item.subtitle.hasPrefix(prefix) ? String(item.subtitle.dropFirst(prefix.count)) : item.subtitle
    }

    var body: some View {
        if item.creator.isEmpty {
            Text(item.subtitle)
                .foregroundStyle(NeptoneTheme(colorScheme).secondary)
        } else if let supplementalText {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    MediaBylineLink(creatorFor: item)
                    Text("·")
                        .foregroundStyle(NeptoneTheme(colorScheme).secondary)
                        .accessibilityHidden(true)
                    supplemental(supplementalText)
                }
                .fixedSize()

                VStack(alignment: .leading, spacing: 3) {
                    MediaBylineLink(creatorFor: item)
                    supplemental(supplementalText)
                }
            }
        } else {
            MediaBylineLink(creatorFor: item)
        }
    }

    @ViewBuilder
    private func supplemental(_ text: String) -> some View {
        if item.kind == .music && item.collectionTitle != nil {
            MediaBylineLink(text, underlined: true) { $0.openAlbum(for: item) }
        } else {
            Text(text)
                .foregroundStyle(NeptoneTheme(colorScheme).secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct MediaBylineLink: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let underlined: Bool
    let action: (AppRouter) -> Void

    init(_ title: String, underlined: Bool = false, action: @escaping (AppRouter) -> Void) {
        self.title = title
        self.underlined = underlined
        self.action = action
    }

    init(creatorFor item: MediaItem) {
        self.init(item.creator) { $0.openCreator(for: item) }
    }

    var body: some View {
        Button {
            action(router)
        } label: {
            Text(title)
                .underline(underlined)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(NeptoneTheme(colorScheme).accent)
        }
        .buttonStyle(.plain)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isLink)
    }
}
