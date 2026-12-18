import SwiftUI

/// What the server can produce (`GET /v1/me` `transcoding`): the profile ladder per kind and
/// its lossy codec. Without it (no `/me` yet, or a server that serves originals only) the
/// pickers offer the fixed qualities.
struct ServerQualityLadders: Equatable {
    var profiles: [MediaKind: [AudioProfile]] = [:]
    var lossyCodec: String?

    init(account: ServerAccount?) {
        profiles = account?.transcodingProfiles ?? [:]
        lossyCodec = account?.lossyCodec
    }

    func ladder(for kind: MediaKind) -> [AudioProfile]? {
        guard let ladder = profiles[kind], !ladder.isEmpty else { return nil }
        // `original` is always available, even when the server lists only transcodes.
        return ladder.contains(.original) ? ladder : [.original] + ladder
    }
}

extension AudioQuality {
    /// "High · 320 kbps" for the fixed choices.
    func label(for kind: MediaKind) -> String {
        let profile = profile(for: kind)
        guard let kbps = profile.kbps else { return title }
        return "\(title) · \(kbps) kbps"
    }
}

/// A quality picker: the server's ladder when it reports one, else the fixed qualities.
struct QualityPicker: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let symbol: String
    var detail: String? = nil
    let kind: MediaKind
    let ladders: ServerQualityLadders
    @Binding var quality: AudioQuality
    @Binding var profile: AudioProfile?
    var identifier: String?

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                // A menu picker's value truncates beside a wrapped label: stack them instead.
                Menu {
                    Picker(title, selection: selection) { options }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        SettingsLabel(title, symbol: symbol, detail: detail)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(currentLabel)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.body)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(NeptoneTheme(colorScheme).accent)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                }
                .accessibilityLabel(title)
                .accessibilityValue(currentLabel)
            } else {
                Picker(selection: selection) { options } label: {
                    SettingsLabel(title, symbol: symbol, detail: detail)
                }
            }
        }
        .accessibilityIdentifier(identifier ?? "")
    }

    /// The server's ladder when it reports one (a profile), else the fixed qualities.
    private var selection: Binding<String> {
        if let ladder = ladders.ladder(for: kind) {
            return Binding(
                get: { (profile ?? quality.profile(for: kind)).resolve(offered: ladder).rawValue },
                set: { profile = AudioProfile($0) }
            )
        }
        return Binding(get: { quality.rawValue }, set: { value in
            quality = AudioQuality(rawValue: value) ?? quality
            profile = nil
        })
    }

    @ViewBuilder private var options: some View {
        if let ladder = ladders.ladder(for: kind) {
            ForEach(ladder, id: \.self) { option in
                Text(option.label(lossyCodec: ladders.lossyCodec)).tag(option.rawValue)
            }
        } else {
            ForEach(AudioQuality.allCases) { option in
                Text(option.label(for: kind)).tag(option.rawValue)
            }
        }
    }

    private var currentLabel: String {
        if let ladder = ladders.ladder(for: kind) {
            return (profile ?? quality.profile(for: kind)).resolve(offered: ladder).label(lossyCodec: ladders.lossyCodec)
        }
        return quality.label(for: kind)
    }
}
