import SwiftUI

/// Settings › Streaming: quality per kind on Wi-Fi and on cellular, and whether to stream on
/// cellular at all. Downloads have their own quality (Settings › Downloads).
struct StreamingSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @State private var quality = PlaybackQuality()
    @State private var loaded = false

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            Section {
                Toggle(isOn: binding(\.streamOnCellular)) {
                    SettingsLabel("Stream on Cellular", symbol: "antenna.radiowaves.left.and.right")
                }
                .accessibilityIdentifier("streaming.cellular")
            } footer: {
                Text(quality.streamOnCellular
                     ? "Downloads always play, on any network."
                     : "On cellular only downloads play. Streaming resumes on Wi-Fi.")
                    .foregroundStyle(theme.secondary)
            }
            .settingsRows(theme)

            ForEach(MediaKind.allCases) { kind in
                Section(kind.title) {
                    picker("On Wi-Fi", symbol: "wifi", kind: kind, keyPath: \.wifi)
                    picker("On Cellular", symbol: "antenna.radiowaves.left.and.right", kind: kind, keyPath: \.cellular)
                        .disabled(!quality.streamOnCellular)
                }
                .settingsRows(theme)
            }

            Section {
                ForEach(AudioQuality.allCases) { option in
                    LabeledContent(option.title) {
                        Text(option.detail).foregroundStyle(theme.secondary)
                    }
                }
            } footer: {
                Text("When the server doesn’t offer the chosen quality for an item, the next lower one plays, or the original.")
                    .foregroundStyle(theme.secondary)
            }
            .settingsRows(theme)
        }
        .settingsForm(theme)
        .settingsPage("Streaming")
        .task {
            guard !loaded else { return }
            quality = dependencies.streamingQuality.quality()
            loaded = true
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PlaybackQuality, Value>) -> Binding<Value> {
        Binding(get: { quality[keyPath: keyPath] }, set: { value in
            quality[keyPath: keyPath] = value
            dependencies.streamingQuality.setQuality(quality)
        })
    }

    private func picker(_ title: String, symbol: String, kind: MediaKind, keyPath: WritableKeyPath<PlaybackQuality.Choice, AudioQuality>) -> some View {
        Picker(selection: Binding(get: { quality[kind][keyPath: keyPath] }, set: { value in
            quality[kind][keyPath: keyPath] = value
            dependencies.streamingQuality.setQuality(quality)
        })) {
            ForEach(AudioQuality.allCases) { option in
                Text(option.title).tag(option)
            }
        } label: {
            SettingsLabel(title, symbol: symbol)
        }
        .accessibilityIdentifier("streaming.\(kind.rawValue).\(keyPath == \.wifi ? "wifi" : "cellular")")
    }
}
