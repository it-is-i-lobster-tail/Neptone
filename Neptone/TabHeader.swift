import SwiftUI

enum MediaTabRoute: Hashable {
    case neptune
}

struct TabHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    @Binding var query: String
    let showsNeptune: Bool
    var searchPrompt: String? = nil

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }
    private var prompt: String {
        if let searchPrompt { return searchPrompt }
        return title == "Settings" ? "Search Settings and FAQ" : "Search \(title)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ScreenTitle(title, pointSize: 43)
                    .lineLimit(1)
                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.4 : 0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if showsNeptune {
                    neptuneLink
                }
            }

            PinnedSearchBar(prompt: prompt, query: $query)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(maxWidth: 650)
        .frame(maxWidth: .infinity)
        .background(theme.background)
    }

    private var neptuneLink: some View {
        NavigationLink(value: MediaTabRoute.neptune) {
            Artwork("NeptunePortrait")
                .frame(width: 46, height: 46)
                .clipShape(.circle)
                .padding(2)
                .background(theme.surface, in: .circle)
                .overlay {
                    Circle()
                        .strokeBorder(theme.accent.opacity(0.45), lineWidth: 1)
                }
                .shadow(color: theme.foreground.opacity(0.12), radius: 5, y: 2)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open Neptune")
        .accessibilityIdentifier("open-neptune")
    }
}

struct PinnedSearchBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isEditing: Bool

    let prompt: String
    @Binding var query: String

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(theme.icon)
                .accessibilityHidden(true)

            TextField(prompt, text: $query, prompt: Text(prompt).foregroundStyle(theme.secondary))
                .font(.body)
                .foregroundStyle(theme.foreground)
                .tint(theme.accent)
                .frame(minHeight: 44)
                .focused($isEditing)
                .submitLabel(.search)
                .onSubmit { isEditing = false }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel(prompt)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(theme.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(minHeight: 48)
        .background(theme.surface, in: .rect(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15)
                .strokeBorder(isEditing ? theme.accent : theme.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .onDisappear { isEditing = false }
    }
}
