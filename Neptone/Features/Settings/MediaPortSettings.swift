import SwiftUI

struct MediaPortSettings: View {
    let transport: Transport
    let account: ServerAccount
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var audiobooks = ""
    @State private var music = ""
    @State private var podcasts = ""
    @State private var ready = false
    @State private var saveFailed = false

    private var ports: MediaPorts? {
        guard let books = MediaPorts.parse(audiobooks),
              let songs = MediaPorts.parse(music),
              let shows = MediaPorts.parse(podcasts) else { return nil }
        return MediaPorts(audiobooks: books, music: songs, podcasts: shows)
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        Form {
            Section {
                field("Audiobooks", text: $audiobooks)
                field("Music", text: $music)
                field("Podcasts", text: $podcasts)
            } header: {
                Text(account.apiAddress)
                    .textCase(nil)
            } footer: {
                if ports == nil {
                    Text("Use port numbers from 1 to 65535 or leave the field blank.")
                        .foregroundStyle(.red)
                } else {
                    Text("Leave a field blank to use the server’s main port. Only enter a separate port if your server supports it. Changes apply to new requests, including streams and downloads.")
                }
            }
            .settingsRows(theme)
            Section {
                Button("Use Dedicated Ports") {
                    audiobooks = "8451"
                    music = "8452"
                    podcasts = "8453"
                }
                Button("Use Main Port for All") {
                    audiobooks = ""
                    music = ""
                    podcasts = ""
                }
            } footer: {
                Text("The standard dedicated ports are 8451 for audiobooks, 8452 for music and 8453 for podcasts.")
            }
            .settingsRows(theme)
        }
        .disabled(!ready)
        .settingsForm(theme)
        .settingsPage("Media Ports")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let ports else { return }
                    Task {
                        do {
                            try await transport.setMediaPorts(ports, deviceID: account.deviceID)
                            dismiss()
                        } catch {
                            saveFailed = true
                        }
                    }
                }
                .disabled(!ready || ports == nil)
            }
        }
        .task {
            guard !ready else { return }
            let saved = await transport.mediaPorts()
            audiobooks = saved.audiobooks == 0 ? "" : String(saved.audiobooks)
            music = saved.music == 0 ? "" : String(saved.music)
            podcasts = saved.podcasts == 0 ? "" : String(saved.podcasts)
            ready = true
        }
        .alert("Couldn’t save media ports", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text("Main"))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 120)
        }
    }
}
