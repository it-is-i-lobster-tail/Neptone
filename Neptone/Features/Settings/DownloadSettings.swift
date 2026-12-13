import SwiftUI

/// Observable view of the downloads repository for the Settings screens and menus.
@MainActor
@Observable
final class DownloadsModel {
    private(set) var downloads: [DownloadRecord] = []
    private(set) var settings = DownloadSettings()
    private(set) var availability: OfflineAvailability = .available(daysRemaining: 30)
    @ObservationIgnored private var repository: (any DownloadsRepository)?
    @ObservationIgnored private var observation: Task<Void, Never>?

    func bind(_ repository: any DownloadsRepository) async {
        guard self.repository == nil else { return }
        self.repository = repository
        await reload()
        let updates = repository.updates()
        observation = Task { [weak self] in
            for await _ in updates { await self?.reload() }
        }
    }

    isolated deinit {
        observation?.cancel()
    }

    func reload() async {
        guard let repository else { return }
        downloads = await repository.downloads()
        settings = await repository.settings()
        availability = await repository.offlineAvailability()
    }

    func record(for ref: MediaRef) -> DownloadRecord? {
        downloads.first { $0.ref == ref }
    }

    func update(_ change: (inout DownloadSettings) -> Void) {
        var updated = settings
        change(&updated)
        settings = updated
        let repository = repository
        Task { await repository?.updateSettings(updated) }
    }

    func download(_ item: MediaItem) {
        let repository = repository
        let request = Self.request(for: item)
        Task { try? await repository?.enqueue(request) }
    }

    /// A multi-file book is requested as the server's `book` download with one part per file.
    static func request(for item: MediaItem, group: DownloadGroup? = nil) -> DownloadRequest {
        var request = DownloadRequest(ref: item.ref, title: item.title, audioVersion: item.audioVersion, expectedDigest: nil, group: group)
        if item.isMultiTrack {
            request.parts = item.tracks.map { DownloadPart(id: $0.id, audioVersion: $0.audioVersion) }
        }
        return request
    }

    /// An album or playlist: the server expands it (`album` / `playlist` downloads) and each
    /// track keeps its own record, progress and Remove.
    func download(_ items: [MediaItem], as group: DownloadGroup) {
        let repository = repository
        let requests = items.filter { $0.kind == .music }.map { Self.request(for: $0, group: group) }
        Task { await repository?.enqueue(requests) }
    }

    func pause(_ ref: MediaRef) { perform { await $0.pause(ref) } }
    func resume(_ ref: MediaRef) { perform { await $0.resume(ref) } }
    func remove(_ ref: MediaRef) { perform { await $0.cancel(ref) } }

    private func perform(_ action: @escaping @Sendable (any DownloadsRepository) async -> Void) {
        guard let repository else { return }
        Task { await action(repository) }
    }

    var usedBytes: Int64 {
        downloads.reduce(0) { $0 + ($1.state == .completed ? ($1.totalBytes ?? $1.receivedBytes) : $1.receivedBytes) }
    }
}

extension DownloadState {
    var title: String {
        switch self {
        case .queued: "Queued"
        case .downloading: "Downloading"
        case .paused: "Paused"
        case .verifying: "Checking"
        case .completed: "Downloaded"
        case .failed: "Failed"
        case .waitingForWiFi: "Waiting for Wi-Fi"
        case .waitingForStorage: "Waiting for space"
        }
    }
}

enum ByteCount {
    static func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    static func capTitle(_ cap: Int64?) -> String {
        cap.map(format) ?? "No Limit"
    }
}

struct DownloadSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @State private var model = DownloadsModel()

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            Section {
                Toggle(isOn: Binding(get: { model.settings.wifiOnly }, set: { value in model.update { $0.wifiOnly = value } })) {
                    SettingsLabel("Download on Wi-Fi Only", symbol: "wifi")
                }
                Picker(selection: Binding(get: { model.settings.storageCapBytes }, set: { value in model.update { $0.storageCapBytes = value } })) {
                    ForEach(DownloadSettings.storageCapChoices, id: \.self) { cap in
                        Text(ByteCount.capTitle(cap)).tag(cap)
                    }
                } label: {
                    SettingsLabel("Storage Limit", symbol: "internaldrive")
                }
            } footer: {
                Text("Using \(ByteCount.format(model.usedBytes)). Downloads are encrypted on this iPhone and stay playable for 30 days after Neptone last reaches your server.")
                    .foregroundStyle(theme.secondary)
            }
            .settingsRows(theme)

            Section {
                profilePicker("Music", symbol: "music.note", keyPath: \.musicProfile)
                profilePicker("Podcasts", symbol: "mic", keyPath: \.podcastProfile)
                profilePicker("Audiobooks", symbol: "book", keyPath: \.audiobookProfile)
                profilePicker("On Cellular", symbol: "antenna.radiowaves.left.and.right", keyPath: \.cellularProfile)
            } header: {
                Text("Download Quality")
            } footer: {
                Text("On Cellular applies to every kind when Wi-Fi Only is off.")
                    .foregroundStyle(theme.secondary)
            }
            .settingsRows(theme)

            if case .lockedUntilReconnect = model.availability, !model.downloads.isEmpty {
                Section {
                    Label("Connect to your server to keep listening to downloads.", systemImage: "lock")
                        .foregroundStyle(theme.secondary)
                }
                .settingsRows(theme)
            }

            Section("Downloads") {
                if model.downloads.isEmpty {
                    Text("Nothing downloaded yet.")
                        .foregroundStyle(theme.secondary)
                } else {
                    ForEach(model.downloads) { record in
                        DownloadListRow(record: record, model: model)
                    }
                }
            }
            .settingsRows(theme)
        }
        .settingsForm(theme)
        .settingsPage("Downloads")
        .task { await model.bind(dependencies.downloads) }
    }

    private func profilePicker(_ title: String, symbol: String, keyPath: WritableKeyPath<DownloadSettings, AudioQuality>) -> some View {
        Picker(selection: Binding(get: { model.settings[keyPath: keyPath] }, set: { value in model.update { $0[keyPath: keyPath] = value } })) {
            ForEach(AudioQuality.allCases) { profile in
                Text(profile.title).tag(profile)
            }
        } label: {
            SettingsLabel(title, symbol: symbol)
        }
    }
}

private struct DownloadListRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let record: DownloadRecord
    let model: DownloadsModel

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        VStack(alignment: .leading, spacing: 4) {
            Text(record.title)
                .foregroundStyle(theme.foreground)
            HStack(spacing: 6) {
                Text(record.state.title)
                if record.state == .downloading || record.state == .paused, record.totalBytes != nil {
                    Text(record.fractionCompleted.formatted(.percent.precision(.fractionLength(0))))
                }
                Text(record.profile.title)
            }
            .font(.footnote)
            .foregroundStyle(theme.secondary)
            if let reason = record.failureReason, record.state == .failed || record.state == .waitingForStorage {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(theme.secondary)
            }
            if record.state == .downloading || record.state == .paused {
                ProgressView(value: record.fractionCompleted)
                    .tint(theme.accent)
            }
        }
        .accessibilityElement(children: .combine)
        .swipeActions {
            Button("Remove", role: .destructive) { model.remove(record.ref) }
            switch record.state {
            case .queued, .downloading, .waitingForWiFi:
                Button("Pause") { model.pause(record.ref) }
            case .paused, .failed, .waitingForStorage:
                Button("Resume") { model.resume(record.ref) }
                    .tint(theme.accent)
            case .verifying, .completed:
                EmptyView()
            }
        }
    }
}

/// "Download" / "Remove Download" for a menu.
struct DownloadMenuButton: View {
    @Environment(\.dependencies) private var dependencies
    @State private var model = DownloadsModel()
    let item: MediaItem

    var body: some View {
        Group {
            if model.record(for: item.ref) != nil {
                Button(role: .destructive) {
                    model.remove(item.ref)
                } label: {
                    Label("Remove Download", systemImage: "trash")
                }
            } else {
                Button {
                    model.download(item)
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
            }
        }
        .task { await model.bind(dependencies.downloads) }
    }
}
