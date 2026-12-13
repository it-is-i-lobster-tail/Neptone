import Foundation

/// Sign-in state for the single NeptoneD server. Account details live in the database; the
/// device credential lives only in the Keychain.
actor StoreAccountRepository: AccountRepository {
    static let credentialAccount = "neptoned.device-credential"

    private let database: AppDatabase
    private let secrets: any SecretStore
    private let broadcaster = Broadcaster<AccountState>()
    private let onSignOut: @Sendable () async -> Void

    init(database: AppDatabase, secrets: any SecretStore, onSignOut: @escaping @Sendable () async -> Void = {}) {
        self.database = database
        self.secrets = secrets
        self.onSignOut = onSignOut
    }

    func state() -> AccountState {
        if let revoked = try? database.value(for: .account), revoked.hasPrefix("revoked:") {
            return .revoked(serverName: String(revoked.dropFirst("revoked:".count)))
        }
        guard let account = try? database.codable(ServerAccount.self, for: .account),
              (try? secrets.data(for: Self.credentialAccount)) ?? nil != nil else { return .signedOut }
        return .signedIn(account)
    }

    nonisolated func stateUpdates() -> AsyncStream<AccountState> { broadcaster.stream() }

    func signIn(_ result: EnrollmentResult) throws {
        try secrets.set(result.credential, for: Self.credentialAccount)
        try database.setCodable(result.account, for: .account)
        broadcaster.send(state())
    }

    /// Removes credentials and, through `onSignOut`, cached content and downloads.
    func signOut() async throws {
        try secrets.set(nil, for: Self.credentialAccount)
        try database.setValue(nil, for: .account)
        await onSignOut()
        broadcaster.send(.signedOut)
    }

    func markRevoked() async {
        let name = state().account?.serverName ?? "NeptoneD"
        try? secrets.set(nil, for: Self.credentialAccount)
        try? database.setValue("revoked:\(name)", for: .account)
        await onSignOut()
        broadcaster.send(.revoked(serverName: name))
    }
}
