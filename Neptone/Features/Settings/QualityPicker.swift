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
    let title: String
    let symbol: String
    let kind: MediaKind
    let ladders: ServerQualityLadders
    @Binding var quality: AudioQuality
    @Binding var profile: AudioProfile?
    var identifier: String?

    var body: some View {
        Group {
            if let ladder = ladders.ladder(for: kind) {
                Picker(selection: Binding(
                    get: { (profile ?? quality.profile(for: kind)).resolve(offered: ladder) },
                    set: { profile = $0 }
                )) {
                    ForEach(ladder, id: \.self) { option in
                        Text(option.label(lossyCodec: ladders.lossyCodec)).tag(option)
                    }
                } label: {
                    SettingsLabel(title, symbol: symbol)
                }
            } else {
                Picker(selection: Binding(
                    get: { quality },
                    set: { quality = $0; profile = nil }
                )) {
                    ForEach(AudioQuality.allCases) { option in
                        Text(option.label(for: kind)).tag(option)
                    }
                } label: {
                    SettingsLabel(title, symbol: symbol)
                }
            }
        }
        .accessibilityIdentifier(identifier ?? "")
    }
}
