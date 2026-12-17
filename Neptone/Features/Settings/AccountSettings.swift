import SwiftUI
import UIKit
import VisionKit

/// Signing this device in to a NeptoneD server. The server shows a QR code (or a code to
/// copy); Neptone parses it into an `EnrollmentPayload`, shows what it's about to trust, and
/// hands it to `EnrollmentService`.
@MainActor
@Observable
final class SignInModel {
    enum Step: Equatable {
        case entry
        case confirm(EnrollmentPayload)
        case enrolling(EnrollmentPayload)
        case done(ServerAccount)
    }

    private(set) var step: Step = .entry
    private(set) var errorMessage: String?
    var codeText = ""

    private let enrollment: any EnrollmentService
    private let account: any AccountRepository
    private let deviceName: String
    private let now: () -> Date

    init(enrollment: any EnrollmentService, account: any AccountRepository,
         deviceName: String = UIDevice.current.name, now: @escaping () -> Date = Date.init) {
        self.enrollment = enrollment
        self.account = account
        self.deviceName = deviceName
        self.now = now
        #if DEBUG
        // UI tests and manual simulator runs: `-enrollmentPayload 'neptone://enroll?…'`
        // pre-fills the paste field (launch arguments land in UserDefaults' argument domain).
        if let text = UserDefaults.standard.string(forKey: "enrollmentPayload") {
            codeText = text
        }
        #endif
    }

    /// Reads a scanned or pasted code. Returns whether it was a valid sign-in code.
    @discardableResult
    func read(_ text: String) -> Bool {
        do {
            let payload = try EnrollmentPayload.parse(text, now: now())
            errorMessage = nil
            step = .confirm(payload)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func submitTypedCode() {
        read(codeText)
    }

    func signIn() async {
        guard case .confirm(let payload) = step else { return }
        step = .enrolling(payload)
        errorMessage = nil
        do {
            let result = try await enrollment.enroll(payload, deviceName: deviceName)
            try await account.signIn(result)
            step = .done(result.account)
        } catch {
            errorMessage = Self.describe(error)
            step = .confirm(payload)
        }
    }

    func startOver() {
        step = .entry
        errorMessage = nil
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case EnrollmentError.rejected(let message): message
        case EnrollmentError.unreachable: "Neptone couldn’t reach the server. Check that this iPhone can reach it and try again."
        case EnrollmentError.untrustedServer: "The server’s identity didn’t match this sign-in code. Generate a new code on the server."
        default: "Signing into MediaVault didn’t work. Try again."
        }
    }
}

@MainActor
@Observable
final class AccountModel {
    private(set) var state: AccountState = .signedOut
    @ObservationIgnored private var observation: Task<Void, Never>?

    func bind(_ repository: any AccountRepository) async {
        guard observation == nil else { return }
        state = await repository.state()
        let updates = repository.stateUpdates()
        observation = Task { [weak self] in
            for await state in updates { self?.state = state }
        }
    }

    isolated deinit {
        observation?.cancel()
    }
}

struct AccountSettingsScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @State private var model = AccountModel()
    @State private var showsSignIn: Bool
    @State private var confirmsSignOut = false
    @State private var keyConflict: Date?

    init(opensSignIn: Bool = false) {
        _showsSignIn = State(initialValue: opensSignIn)
    }

    /// The note for each state that isn't signed in. Real server names show as received; only
    /// a revoked marker can hold the old app fallback name, so only that one is mapped.
    static func message(for state: AccountState) -> String? {
        switch state {
        case .signedOut:
            "Sign into MediaVault to listen to your music, podcasts and audiobooks."
        case .revoked(let serverName):
            "This iPhone was removed from \(LegacyBranding.revokedServerName(serverName)). Its downloads have been erased. Sign into MediaVault again with a new code from the server."
        case .needsReenrollment(let account):
            "This iPhone’s sign-in to \(account.serverName) has expired. Sign into MediaVault again with a new code from the server. Your downloads stay on this iPhone."
        case .disabled(let account):
            "Your account on \(account.serverName) is turned off. Ask the person who runs the server to turn it back on."
        case .signedIn:
            nil
        }
    }

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        Form {
            switch model.state {
            case .signedOut, .revoked, .needsReenrollment:
                signedOutSection(theme, message: Self.message(for: model.state) ?? "")
            case .disabled:
                Section {
                    Text(Self.message(for: model.state) ?? "")
                        .foregroundStyle(theme.secondary)
                        .accessibilityIdentifier("account.disabled")
                    Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        confirmsSignOut = true
                    }
                }
                .settingsRows(theme)
            case .signedIn(let account):
                if keyConflict != nil {
                    Section {
                        Label("Another device may be using this iPhone’s sign-in", systemImage: "exclamationmark.shield")
                            .foregroundStyle(theme.foreground)
                            .accessibilityIdentifier("renewalConflict")
                    } footer: {
                        Text("\(account.serverName) renewed this iPhone’s certificate for a key this iPhone doesn’t have, so its key was probably copied. Ask your administrator to revoke this device, then sign into MediaVault again with a new code.")
                            .foregroundStyle(theme.secondary)
                    }
                    .settingsRows(theme)
                }
                Section("Server") {
                    LabeledContent("Name", value: account.serverName)
                    LabeledContent("Address", value: account.apiAddress)
                }
                .settingsRows(theme)

                Section {
                    LabeledContent("Name", value: account.deviceName ?? UIDevice.current.name)
                        .accessibilityIdentifier("device.name")
                    LabeledContent("Device ID") {
                        Text(account.deviceID).font(.footnote.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                    LabeledContent("Certificate Expires", value: account.certificateNotAfter.map(Self.date) ?? "Unknown")
                        .accessibilityIdentifier("device.expires")
                    LabeledContent("Renews After", value: account.certificateRenewAfter.map(Self.date) ?? "Unknown")
                        .accessibilityIdentifier("device.renewAfter")
                } header: {
                    Text("This iPhone")
                } footer: {
                    Text("Neptone renews this iPhone’s certificate automatically after the renewal date while it can reach the server.")
                        .foregroundStyle(theme.secondary)
                }
                .settingsRows(theme)

                Section("Libraries") {
                    ForEach(MediaKind.allCases) { kind in
                        LabeledContent {
                            Text(account.grants.contains { $0.kind == kind } ? "Shared" : "Not shared")
                                .foregroundStyle(theme.secondary)
                        } label: {
                            SettingsLabel(kind.title, symbol: kind.icon)
                        }
                    }
                }
                .settingsRows(theme)

                Section {
                    Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        confirmsSignOut = true
                    }
                } footer: {
                    Text("Signing out removes this server’s library and downloads from this iPhone.")
                        .foregroundStyle(theme.secondary)
                }
                .settingsRows(theme)
            }
        }
        .settingsForm(theme)
        .settingsPage(SettingsCopy.server)
        .task { await model.bind(dependencies.account) }
        .task {
            guard let transport = dependencies.transport else { return }
            keyConflict = await transport.renewalConflict()
            for await event in transport.events() where event == .renewalConflict {
                keyConflict = await transport.renewalConflict()
            }
        }
        .sheet(isPresented: $showsSignIn) {
            SignInSheet(model: SignInModel(enrollment: dependencies.enrollment, account: dependencies.account))
        }
        .confirmationDialog("Sign out of this server?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                let account = dependencies.account
                Task { try? await account.signOut() }
            }
        } message: {
            Text("This iPhone’s sign-in, and the library and downloads on it, will be erased. You’ll need a new code from the server to sign into MediaVault again.")
        }
    }

    private static func date(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }

    private func signedOutSection(_ theme: NeptoneTheme, message: String) -> some View {
        Section {
            Button {
                showsSignIn = true
            } label: {
                SettingsLabel(SettingsCopy.signIn, symbol: "qrcode.viewfinder")
            }
            .accessibilityIdentifier("signInToMediaVault")
        } footer: {
            Text(message)
                .foregroundStyle(theme.secondary)
        }
        .settingsRows(theme)
    }
}

struct SignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State var model: SignInModel
    @State private var showsScanner = false

    var body: some View {
        let theme = NeptoneTheme(colorScheme)

        NavigationStack {
            Form {
                switch model.step {
                case .entry:
                    entry(theme)
                case .confirm(let payload), .enrolling(let payload):
                    confirm(payload, theme: theme)
                case .done(let account):
                    Section {
                        Label(SettingsCopy.signedInto(account.serverName), systemImage: "checkmark.circle")
                            .foregroundStyle(theme.foreground)
                    }
                    .settingsRows(theme)
                }

                if let message = LegacyBranding.text(model.errorMessage) {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(theme.secondary)
                            .accessibilityIdentifier("signInError")
                    }
                    .settingsRows(theme)
                }
            }
            .settingsForm(theme)
            .navigationTitle(SettingsCopy.signIn)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
            .sheet(isPresented: $showsScanner) {
                SignInScanner { text in
                    if model.read(text) { showsScanner = false }
                }
            }
            .onChange(of: model.step) { _, step in
                if case .done = step { dismiss() }
            }
        }
    }

    @ViewBuilder
    private func entry(_ theme: NeptoneTheme) -> some View {
        Section {
            Button {
                showsScanner = true
            } label: {
                SettingsLabel("Scan QR Code", symbol: "qrcode.viewfinder")
            }
        } footer: {
            Text("On your MediaVault server, create a sign-in code for this iPhone, then scan the QR code it shows.")
                .foregroundStyle(theme.secondary)
        }
        .settingsRows(theme)

        Section {
            TextField("Sign-In Code", text: $model.codeText, prompt: Text("neptone://enroll?…"), axis: .vertical)
                .lineLimit(2...5)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
                .accessibilityIdentifier("signInCode")
            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                model.codeText = text
                model.read(text)
            }
            Button("Continue") { model.submitTypedCode() }
                .disabled(model.codeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("signInContinue")
        } header: {
            Text("Or Paste the Code")
        }
        .settingsRows(theme)
    }

    @ViewBuilder
    private func confirm(_ payload: EnrollmentPayload, theme: NeptoneTheme) -> some View {
        let enrolling = if case .enrolling = model.step { true } else { false }

        Section {
            LabeledContent("Server", value: payload.serverName)
            LabeledContent("Address", value: payload.apiAddress)
            LabeledContent("Fingerprint", value: Self.shortFingerprint(payload.serverCASHA256))
            LabeledContent("Code Expires", value: payload.expiresAt.formatted(date: .omitted, time: .shortened))
        } header: {
            Text("Confirm Server")
        } footer: {
            Text("Check that the fingerprint matches the one your server shows. Neptone will only trust a server with this fingerprint.")
                .foregroundStyle(theme.secondary)
        }
        .settingsRows(theme)

        Section {
            Button {
                Task { await model.signIn() }
            } label: {
                HStack {
                    Text(enrolling ? SettingsCopy.signingIn : SettingsCopy.signIn)
                    if enrolling {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(enrolling)
            .accessibilityIdentifier("signInConfirm")
            Button("Use a Different Code") { model.startOver() }
                .disabled(enrolling)
        }
        .settingsRows(theme)
    }

    /// The first 16 characters of the base64url fingerprint in groups of four, for comparing
    /// by eye with the `server_ca_sha256` the server shows.
    nonisolated static func shortFingerprint(_ fingerprint: String) -> String {
        let prefix = Array(fingerprint.prefix(16))
        return stride(from: 0, to: prefix.count, by: 4).map { String(prefix[$0..<min($0 + 4, prefix.count)]) }.joined(separator: " ")
    }
}

/// QR scanning with VisionKit's DataScanner. Falls back to a message where the camera or
/// scanner isn't available (e.g. the simulator); pasting the code always works.
private struct SignInScanner: View {
    @Environment(\.dismiss) private var dismiss
    let found: (String) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    QRScannerView(found: found)
                        .ignoresSafeArea()
                } else {
                    ContentUnavailableView(
                        "Scanning Isn’t Available",
                        systemImage: "camera",
                        description: Text("Allow camera access in Settings, or paste the sign-in code instead.")
                    )
                }
            }
            .navigationTitle("Scan Sign-In Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
        }
    }
}

private struct QRScannerView: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.found = found
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var found: (String) -> Void

        init(found: @escaping (String) -> Void) {
            self.found = found
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                if case .barcode(let barcode) = item, let text = barcode.payloadStringValue {
                    found(text)
                    return
                }
            }
        }
    }
}
