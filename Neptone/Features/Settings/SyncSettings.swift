import SwiftUI

/// What needs the listener's attention, most serious first.
enum SyncHealth: Equatable {
    case signedOut
    case revoked(server: String)
    case disabled(server: String)
    case needsReenrollment(server: String)
    case unreachable(lastSuccess: Date?)
    case needsChoice(Int)
    case failedChanges(Int)
    case unreadable
    case pending
    case ok

    /// Stable names for UI tests (`sync.status.<name>`).
    var name: String {
        switch self {
        case .signedOut: "signedOut"
        case .revoked: "revoked"
        case .disabled: "disabled"
        case .needsReenrollment: "reenroll"
        case .unreachable: "unreachable"
        case .needsChoice: "conflicts"
        case .failedChanges: "failed"
        case .unreadable: "unreadable"
        case .pending: "pending"
        case .ok: "ok"
        }
    }

    var symbol: String {
        switch self {
        case .signedOut: "person.crop.circle.badge.questionmark"
        case .revoked: "iphone.slash"
        case .disabled: "person.crop.circle.badge.xmark"
        case .needsReenrollment: "key"
        case .unreachable: "wifi.slash"
        case .needsChoice: "arrow.triangle.branch"
        case .failedChanges: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
        case .unreadable: "externaldrive.badge.exclamationmark"
        case .pending: "clock.arrow.circlepath"
        case .ok: "checkmark.icloud"
        }
    }

    var title: String {
        switch self {
        case .signedOut: "Not signed into MediaVault"
        case .revoked: "This iPhone was removed"
        case .disabled: "Account turned off"
        case .needsReenrollment: "Sign into MediaVault again"
        case .unreachable: "Can’t reach your server"
        case .needsChoice(let count): count == 1 ? "A change needs your choice" : "\(count) changes need your choice"
        case .failedChanges(let count): count == 1 ? "A change wasn’t saved" : "\(count) changes weren’t saved"
        case .unreadable: "Can’t check sync status"
        case .pending: "Waiting to sync"
        case .ok: "Up to date"
        }
    }

    var message: String {
        switch self {
        case .signedOut: "Sign into MediaVault to sync your library."
        case .revoked(let server): "\(LegacyBranding.revokedServerName(server)) removed this iPhone, and its downloads were erased. Sign into MediaVault again with a new code from the server."
        case .disabled(let server): "Your account on \(server) is turned off. Ask the person who runs the server to turn it back on. Your library and downloads stay on this iPhone."
        case .needsReenrollment(let server): "This iPhone’s sign-in to \(server) has expired. Sign into MediaVault again with a new code from the server. Your downloads stay on this iPhone."
        case .unreachable(let lastSuccess):
            if let lastSuccess {
                "Last synced \(lastSuccess.formatted(.relative(presentation: .named))). Downloads keep playing. Changes are saved on this iPhone and sent when the server is back."
            } else {
                "Downloads keep playing. Changes are saved on this iPhone and sent when the server is back."
            }
        case .needsChoice: "This iPhone and another device changed the same thing. Choose which to keep."
        case .failedChanges: "The server refused some changes. Try them again or discard them."
        case .unreadable: "This iPhone couldn’t read your saved changes. Try Sync Now again."
        case .pending: "Some changes are still on this iPhone. Use Sync Now to retry."
        case .ok: "Everything on this iPhone matches your server."
        }
    }

    /// Whether the library shows a status line for it.
    var isAttention: Bool {
        switch self {
        case .signedOut, .pending, .ok: false
        default: true
        }
    }

    var opensSignIn: Bool {
        switch self {
        case .revoked, .needsReenrollment, .signedOut: true
        default: false
        }
    }
}

@MainActor
@Observable
final class SyncModel {
    private(set) var issues = SyncIssues()
    private var readFailed = false
    private(set) var progressConflicts: [ProgressConflict] = []
    private(set) var account: AccountState = .signedOut
    @ObservationIgnored private var dependencies: AppDependencies?
    @ObservationIgnored private var observations: [Task<Void, Never>] = []

    func bind(_ dependencies: AppDependencies) async {
        guard self.dependencies == nil else { return }
        self.dependencies = dependencies
        await reload()
        let streams: [AsyncStream<Void>] = [
            dependencies.listening.changes(),
            dependencies.downloads.updates(),
            dependencies.syncIssues?.changes(),
        ].compactMap { $0 }
        for stream in streams {
            observations.append(Task { [weak self] in
                for await _ in stream { await self?.reload() }
            })
        }
        let accountUpdates = dependencies.account.stateUpdates()
        observations.append(Task { [weak self] in
            for await state in accountUpdates { self?.account = state }
        })
    }

    isolated deinit {
        observations.forEach { $0.cancel() }
    }

    func reload() async {
        guard let dependencies else { return }
        account = await dependencies.account.state()
        do {
            issues = try await dependencies.syncIssues?.issues() ?? SyncIssues()
            progressConflicts = try await dependencies.listening.progressConflicts()
            readFailed = false
        } catch {
            readFailed = true
        }
    }

    var health: SyncHealth {
        switch account {
        case .signedOut: return .signedOut
        case .revoked(let server): return .revoked(server: server)
        case .disabled(let account): return .disabled(server: account.serverName)
        case .needsReenrollment(let account): return .needsReenrollment(server: account.serverName)
        case .signedIn: break
        }
        if readFailed { return .unreadable }
        if let reachability = issues.reachability, reachability.isUnreachable {
            return .unreachable(lastSuccess: reachability.lastSuccess)
        }
        let choices = progressConflicts.count + issues.playlistConflicts.count
        if choices > 0 { return .needsChoice(choices) }
        if !issues.failedChanges.isEmpty { return .failedChanges(issues.failedChanges.count) }
        return issues.pendingCount > 0 ? .pending : .ok
    }

    var attentionCount: Int {
        progressConflicts.count + issues.playlistConflicts.count + issues.failedChanges.count
    }

    func resolve(_ conflict: ProgressConflict, keeping choice: ProgressConflict.Choice) {
        perform { try await $0.listening.resolveConflict(conflict, keeping: choice) }
    }

    func resolve(_ conflict: PlaylistConflict, choosing choice: PlaylistConflict.Choice) {
        perform { try await $0.syncIssues?.resolve(conflict, choosing: choice) }
    }

    func retry(_ change: FailedChange) { perform { try await $0.syncIssues?.retry(change) } }
    func discard(_ change: FailedChange) { perform { try await $0.syncIssues?.discard(change) } }
    func syncNow() { dependencies?.server?.requestRefresh() }

    /// Applies the choice, then asks the server session to push it.
    private func perform(_ action: @escaping @Sendable (AppDependencies) async throws -> Void) {
        guard let dependencies else { return }
        Task {
            try? await action(dependencies)
            await reload()
            dependencies.server?.requestRefresh()
        }
    }

    /// The title of a book or episode, for conflict rows.
    func title(for ref: MediaRef, in library: LibraryModel) -> String {
        library.item(for: ref)?.title ?? "An item"
    }
}

struct SyncSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @Environment(ListeningSession.self) private var session
    @Environment(AppRouter.self) private var router
    @State private var model = SyncModel()
    @State private var progressChoice: ProgressConflict?
    @State private var playlistChoice: PlaylistConflict?

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let health = model.health

        Form {
            Section {
                SyncStatusRow(health: health)
                if health.opensSignIn {
                    Button {
                        router.openSignIn()
                    } label: {
                        SettingsLabel(SettingsCopy.signIn, symbol: "qrcode.viewfinder")
                    }
                    .accessibilityIdentifier("sync.signIn")
                }
                if case .signedIn = model.account {
                    Button {
                        model.syncNow()
                    } label: {
                        SettingsLabel("Sync Now", symbol: "arrow.triangle.2.circlepath")
                    }
                    .accessibilityIdentifier("sync.now")
                }
            } footer: {
                if model.issues.pendingCount > 0 {
                    Text(model.issues.pendingCount == 1 ? "1 change waiting to sync." : "\(model.issues.pendingCount) changes waiting to sync.")
                        .foregroundStyle(theme.secondary)
                }
            }
            .settingsRows(theme)

            if !model.progressConflicts.isEmpty || !model.issues.playlistConflicts.isEmpty {
                Section("Needs Your Choice") {
                    ForEach(model.progressConflicts) { conflict in
                        Button {
                            progressChoice = conflict
                        } label: {
                            SettingsLabel(model.title(for: conflict.ref, in: session.libraryModel), symbol: "bookmark", detail: "Position changed on two devices")
                        }
                        .accessibilityIdentifier("sync.progressConflict")
                    }
                    ForEach(model.issues.playlistConflicts) { conflict in
                        Button {
                            playlistChoice = conflict
                        } label: {
                            SettingsLabel(conflict.title, symbol: "music.note.list", detail: "Changed here and on another device")
                        }
                        .accessibilityIdentifier("sync.playlistConflict")
                    }
                }
                .settingsRows(theme)
            }

            if !model.issues.failedChanges.isEmpty {
                Section {
                    ForEach(model.issues.failedChanges) { change in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(change.summary)
                                .foregroundStyle(theme.foreground)
                            Text(change.reason)
                                .font(.footnote)
                                .foregroundStyle(theme.secondary)
                            HStack(spacing: 16) {
                                if change.canRetry {
                                    Button("Try Again") { model.retry(change) }
                                        .accessibilityIdentifier("sync.retry")
                                }
                                Button("Discard", role: .destructive) { model.discard(change) }
                                    .accessibilityIdentifier("sync.discard")
                            }
                            .buttonStyle(.borderless)
                            .font(.subheadline.weight(.semibold))
                            .padding(.top, 2)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("sync.failedChange")
                    }
                } header: {
                    Text("Not Saved")
                } footer: {
                    Text("Discarding keeps what’s on your server. Discarding a new item also removes its unsent edits from this iPhone.")
                        .foregroundStyle(theme.secondary)
                }
                .settingsRows(theme)
            }
        }
        .settingsForm(theme)
        .settingsPage("Sync")
        .task { await model.bind(dependencies) }
        .sheet(item: $progressChoice) { conflict in
            ProgressConflictSheet(conflict: conflict, title: model.title(for: conflict.ref, in: session.libraryModel)) { choice in
                model.resolve(conflict, keeping: choice)
            }
        }
        .sheet(item: $playlistChoice) { conflict in
            PlaylistConflictSheet(conflict: conflict) { choice in
                model.resolve(conflict, choosing: choice)
            }
        }
    }
}

struct SyncStatusRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let health: SyncHealth

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(health.title)
                    .foregroundStyle(theme.foreground)
                Text(health.message)
                    .font(.footnote)
                    .foregroundStyle(theme.secondary)
            }
        } icon: {
            Image(systemName: health.symbol)
                .foregroundStyle(health.isAttention ? theme.accent : theme.icon)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sync.status.\(health.name)")
    }
}

/// A status above the library when sync needs attention; opens Settings › Sync.
struct SyncStatusBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppRouter.self) private var router
    let model: SyncModel

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let health = model.health

        if health.isAttention {
                Button {
                    router.openSettings(.sync)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: health.symbol)
                            .font(.title3)
                            .foregroundStyle(theme.accent)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(health.title)
                                .fixedSize(horizontal: false, vertical: true)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(theme.foreground)
                            Text(health.message)
                                .font(.footnote)
                                .foregroundStyle(theme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(theme.secondary)
                    }
                    .padding(14)
                    .background(theme.surface, in: .rect(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(theme.border))
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("library.syncStatus.\(health.name)")
        }
    }
}

/// Two positions for the same book or episode: this iPhone's and the server's.
struct ProgressConflictSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @State private var deviceName: String?
    let conflict: ProgressConflict
    let title: String
    let choose: (ProgressConflict.Choice) -> Void

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        NavigationStack {
            Form {
                Section {
                    Text("\(title) was played on this iPhone and on another device. Which position do you want to keep?")
                        .foregroundStyle(theme.secondary)
                }
                .settingsRows(theme)

                Section {
                    choice(
                        device: deviceName ?? "This iPhone",
                        position: conflict.localPosition, finished: conflict.localIsFinished,
                        time: conflict.localUpdatedAt.map { "Saved \($0.formatted(.relative(presentation: .named)))" } ?? "Saved on this iPhone",
                        symbol: "iphone", id: "conflict.keepLocal"
                    ) { choose(.local) }
                    choice(
                        device: "Your server",
                        position: conflict.serverPosition, finished: conflict.serverIsFinished,
                        time: "From another device", symbol: "server.rack", id: "conflict.keepServer"
                    ) { choose(.server) }
                }
                .settingsRows(theme)
            }
            .settingsForm(theme)
            .navigationTitle("Choose a Position")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Later") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .task {
            if case .signedIn(let account) = await dependencies.account.state() { deviceName = account.deviceName }
        }
    }

    private func choice(device: String, position: TimeInterval, finished: Bool, time: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            SettingsLabel(finished ? "Finished" : Self.format(position), symbol: symbol, detail: "\(device) · \(time)")
        }
        .accessibilityIdentifier(id)
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// A playlist changed here and elsewhere.
struct PlaylistConflictSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let conflict: PlaylistConflict
    let choose: (PlaylistConflict.Choice) -> Void

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        NavigationStack {
            Form {
                Section {
                    Text("\u{201C}\(conflict.title)\u{201D} was changed on this iPhone and on another device.")
                        .foregroundStyle(theme.secondary)
                }
                .settingsRows(theme)

                Section {
                    option("Keep My Changes", symbol: "iphone", detail: "Apply this iPhone’s \(conflict.editCount == 1 ? "edit" : "\(conflict.editCount) edits") on top of the server’s version", id: "conflict.keepMine", .keepMine)
                    option("Use the Server’s Version", symbol: "server.rack", detail: "Discard this iPhone’s changes", id: "conflict.takeServers", .takeServers)
                    option("Keep Both", symbol: "plus.square.on.square", detail: "Save this iPhone’s version as \u{201C}\(conflict.title) (Copy)\u{201D}", id: "conflict.duplicate", .duplicate)
                }
                .settingsRows(theme)
            }
            .settingsForm(theme)
            .navigationTitle("Playlist Changed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Later") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func option(_ title: String, symbol: String, detail: String, id: String, _ choice: PlaylistConflict.Choice) -> some View {
        Button {
            choose(choice)
            dismiss()
        } label: {
            SettingsLabel(title, symbol: symbol, detail: detail)
        }
        .accessibilityIdentifier(id)
    }
}
