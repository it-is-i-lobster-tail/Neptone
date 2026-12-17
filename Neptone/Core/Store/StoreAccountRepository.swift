import Foundation

/// Sign-in state for the single NeptoneD server. Account details live in the database; the
/// device credential lives only in the Keychain.
actor StoreAccountRepository: AccountRepository {
    static let credentialAccount = "neptoned.device-credential"

    private let database: AppDatabase
    private let secrets: any SecretStore
    private let broadcaster = Broadcaster<AccountState>()
    private let onSignOut: @Sendable () async -> Void
    private let now: @Sendable () -> Date

    init(database: AppDatabase, secrets: any SecretStore, now: @escaping @Sendable () -> Date = Date.init,
         onSignOut: @escaping @Sendable () async -> Void = {}) {
        self.database = database
        self.secrets = secrets
        self.now = now
        self.onSignOut = onSignOut
    }

    func state() -> AccountState {
        if let revoked = try? database.value(for: .account), revoked.hasPrefix("revoked:") {
            return .revoked(serverName: String(revoked.dropFirst("revoked:".count)))
        }
        guard let account = try? database.codable(ServerAccount.self, for: .account) else { return .signedOut }
        switch try? database.value(for: .accountStatus) {
        case "disabled": return .disabled(account)
        case "reenroll": return .needsReenrollment(account)
        default: break
        }
        guard let stored = (try? secrets.data(for: Self.credentialAccount)) ?? nil else { return .signedOut }
        // An expired certificate can't renew (the server refuses it in the handshake).
        if let credential = try? CredentialStore.decode(stored), credential.notAfter <= now() {
            return .needsReenrollment(account)
        }
        return .signedIn(account)
    }

    nonisolated func stateUpdates() -> AsyncStream<AccountState> { broadcaster.stream() }

    func signIn(_ result: EnrollmentResult) throws {
        try secrets.set(nil, for: CredentialStore.renewalConflictAccount)
        try secrets.set(nil, for: CredentialStore.renewalKeyAccount)
        try secrets.set(nil, for: CredentialStore.pendingAccount)
        try secrets.set(result.credential, for: Self.credentialAccount)
        try database.setCodable(result.account, for: .account)
        try database.setValue(nil, for: .accountStatus)
        broadcaster.send(state())
    }

    /// Removes credentials and, through `onSignOut`, cached content and downloads.
    func signOut() async throws {
        try secrets.set(nil, for: CredentialStore.renewalConflictAccount)
        try secrets.set(nil, for: CredentialStore.renewalKeyAccount)
        try secrets.set(nil, for: CredentialStore.pendingAccount)
        try secrets.set(nil, for: Self.credentialAccount)
        try database.setValue(nil, for: .account)
        try database.setValue(nil, for: .accountStatus)
        await onSignOut()
        broadcaster.send(.signedOut)
    }

    func markRevoked() async {
        let name = state().account?.serverName ?? "MediaVault"
        try? secrets.set(nil, for: CredentialStore.renewalConflictAccount)
        try? secrets.set(nil, for: CredentialStore.renewalKeyAccount)
        try? secrets.set(nil, for: CredentialStore.pendingAccount)
        try? secrets.set(nil, for: Self.credentialAccount)
        try? database.setValue("revoked:\(name)", for: .account)
        try? database.setValue(nil, for: .accountStatus)
        await onSignOut()
        broadcaster.send(.revoked(serverName: name))
    }

    func markDisabled() async {
        guard state().account != nil || (try? database.value(for: .accountStatus)) != nil else { return }
        try? database.setValue("disabled", for: .accountStatus)
        broadcaster.send(state())
    }

    /// The credential is useless now, so it's removed; the account record stays so the
    /// library remains browsable until the listener signs in again.
    func markNeedsReenrollment() async {
        guard (try? database.codable(ServerAccount.self, for: .account)) != nil else { return }
        try? secrets.set(nil, for: CredentialStore.renewalKeyAccount)
        try? secrets.set(nil, for: CredentialStore.pendingAccount)
        try? secrets.set(nil, for: Self.credentialAccount)
        try? database.setValue("reenroll", for: .accountStatus)
        broadcaster.send(state())
    }

    func update(from me: ServerAccount) async {
        guard var account = try? database.codable(ServerAccount.self, for: .account) else { return }
        account.grants = me.grants
        account.displayName = me.displayName
        account.features = me.features
        account.durableCreates = me.durableCreates
        account.certificateNotAfter = me.certificateNotAfter
        account.certificateRenewAfter = me.certificateRenewAfter
        account.deviceName = me.deviceName
        account.renewalAvailable = me.renewalAvailable
        account.transcodingProfiles = me.transcodingProfiles
        account.lossyCodec = me.lossyCodec
        if !me.deviceID.isEmpty { account.deviceID = me.deviceID }
        try? database.setCodable(account, for: .account)
        if (try? database.value(for: .accountStatus)) == "disabled" { try? database.setValue(nil, for: .accountStatus) }
        broadcaster.send(state())
    }
}
