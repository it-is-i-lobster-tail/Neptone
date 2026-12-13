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
    /// The latest settings write; each waits for the one before it.
    @ObservationIgnored private var settingsWrite: Task<Void, Never>?
    @ObservationIgnored private var pendingSettingsWrites = 0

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
        // A reload between a change and its write would show the older stored settings.
        let stored = await repository.settings()
        if pendingSettingsWrites == 0 { settings = stored }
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
        // One write after another, in the order of the changes: the last change wins.
        let previous = settingsWrite
        pendingSettingsWrites += 1
        settingsWrite = Task {
            await previous?.value
            await repository?.updateSettings(updated)
            pendingSettingsWrites -= 1
        }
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
        downloads.reduce(0) { $0 + Self.bytes($1) }
    }

    /// Space used per kind (Settings › Downloads › Storage).
    func usedBytes(for kind: MediaKind) -> Int64 {
        downloads.filter { $0.ref.kind == kind }.reduce(0) { $0 + Self.bytes($1) }
    }

    func count(for kind: MediaKind) -> Int {
        downloads.count { $0.ref.kind == kind }
    }

    private static func bytes(_ record: DownloadRecord) -> Int64 {
        record.state == .completed ? (record.totalBytes ?? record.receivedBytes) : record.receivedBytes
    }

    /// Erases every download on this iPhone (and releases them on the server).
    func removeAll() { perform { await $0.removeAll() } }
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
    /// Binary units, like the storage limit choices (10 GiB reads "10 GB", not "10.74 GB"),
    /// so the space used and the limit compare directly.
    static func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .memory))
    }

    static func capTitle(_ cap: Int64?) -> String {
        cap.map(format) ?? "No Limit"
    }
}

struct DownloadSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @Environment(ListeningSession.self) private var session
    @State private var model = DownloadsModel()
    @State private var confirmsRemoveAll = false
    @State private var ladders = ServerQualityLadders(account: nil)

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            Section {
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

            kindSection(.music, theme: theme)

            Section {
                kindRows(.podcasts)
                Toggle(isOn: Binding(get: { model.settings.autoDownloadNewEpisodes }, set: { value in model.update { $0.autoDownloadNewEpisodes = value } })) {
                    SettingsLabel("Auto-Download New Episodes", symbol: "arrow.down.circle.dotted")
                }
                .accessibilityIdentifier("downloads.autoDownload")
                if model.settings.autoDownloadNewEpisodes {
                    ForEach(session.libraryModel.shows.filter(\.isFollowed)) { show in
                        Toggle(isOn: Binding(
                            get: { !model.settings.autoDownloadExcludedShows.contains(show.id) },
                            set: { on in model.update { if on { $0.autoDownloadExcludedShows.remove(show.id) } else { $0.autoDownloadExcludedShows.insert(show.id) } } }
                        )) {
                            Text(show.title).foregroundStyle(theme.foreground)
                        }
                        .accessibilityIdentifier("downloads.autoDownload.show")
                    }
                }
            } header: {
                Text(MediaKind.podcasts.title)
            } footer: {
                Text("\(cellularFooter(.podcasts)) New episodes of the shows you follow download when they appear\(model.settings.downloadsOverCellular(.podcasts) ? "" : ", on Wi-Fi").")
                    .foregroundStyle(theme.secondary)
            }
            .settingsRows(theme)

            kindSection(.audiobooks, theme: theme)

            Section {
                ForEach(MediaKind.allCases) { kind in
                    LabeledContent {
                        Text(model.count(for: kind) == 0 ? "None" : ByteCount.format(model.usedBytes(for: kind)))
                            .foregroundStyle(theme.secondary)
                    } label: {
                        SettingsLabel(kind.title, symbol: kind.icon, detail: model.count(for: kind) == 1 ? "1 item" : "\(model.count(for: kind)) items")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("storage.\(kind.rawValue)")
                }
                Button(role: .destructive) {
                    confirmsRemoveAll = true
                } label: {
                    SettingsLabel("Remove All Downloads", symbol: "trash")
                }
                .disabled(model.downloads.isEmpty)
                .accessibilityIdentifier("storage.removeAll")
            } header: {
                Text("Storage")
            } footer: {
                Text("Using \(ByteCount.format(model.usedBytes)) in all.")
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
        .task {
            ladders = ServerQualityLadders(account: await dependencies.account.state().account)
            await model.bind(dependencies.downloads)
        }
        .confirmationDialog("Remove all downloads?", isPresented: $confirmsRemoveAll, titleVisibility: .visible) {
            Button("Remove All Downloads", role: .destructive) { model.removeAll() }
                .accessibilityIdentifier("storage.confirmRemoveAll")
        } message: {
            Text("\(ByteCount.format(model.usedBytes)) of music, podcasts and audiobooks will be erased from this iPhone. You can download them again.")
        }
    }

    private func kindSection(_ kind: MediaKind, theme: NeptoneTheme) -> some View {
        Section {
            kindRows(kind)
        } header: {
            Text(kind.title)
        } footer: {
            Text(cellularFooter(kind))
                .foregroundStyle(theme.secondary)
        }
        .settingsRows(theme)
    }

    /// A kind's download quality, its "Download over Cellular" switch and, when that is on,
    /// its cellular quality.
    @ViewBuilder
    private func kindRows(_ kind: MediaKind) -> some View {
        profilePicker("Download Quality", symbol: "dial.medium", kind: kind, onCellular: false)
        let overCellular = DownloadSettings.overCellularKeyPath(for: kind)
        Toggle(isOn: Binding(get: { model.settings[keyPath: overCellular] }, set: { value in model.update { $0[keyPath: overCellular] = value } })) {
            SettingsLabel("Download over Cellular", symbol: "antenna.radiowaves.left.and.right")
        }
        .accessibilityIdentifier("downloads.cellular.\(kind.rawValue)")
        if model.settings[keyPath: overCellular] {
            profilePicker("Cellular Quality", symbol: "cellularbars", kind: kind, onCellular: true)
        }
    }

    private func cellularFooter(_ kind: MediaKind) -> String {
        model.settings.downloadsOverCellular(kind)
            ? "Downloads over cellular use the cellular quality."
            : "Downloads wait for Wi-Fi while you are on cellular."
    }

    private func profilePicker(_ title: String, symbol: String, kind: MediaKind, onCellular: Bool) -> some View {
        let keyPath = DownloadSettings.qualityKeyPath(for: kind, onCellular: onCellular)
        let key = DownloadSettings.profileKey(for: kind, onCellular: onCellular)
        return QualityPicker(
            title: title, symbol: symbol, kind: kind, ladders: ladders,
            quality: Binding(get: { model.settings[keyPath: keyPath] }, set: { value in model.update { $0[keyPath: keyPath] = value } }),
            profile: Binding(get: { model.settings.profileChoices[key] }, set: { value in model.update { $0.profileChoices[key] = value } }),
            identifier: "downloads.quality.\(key)"
        )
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
