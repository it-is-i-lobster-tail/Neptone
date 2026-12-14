import Foundation

/// Everything the device needs to talk to its server: the key (as stored), its certificate
/// chain, the pinned server root and the identity the server assigned. Stored as one Keychain
/// item (this-device-only, after first unlock, never synchronized) so a credential is always
/// written and replaced atomically.
struct DeviceCredential: Codable, Hashable, Sendable {
    var keyKind: DeviceKeyKind
    var keyData: Data
    var publicKey: Data
    /// Leaf + issuing intermediate, PEM.
    var chainPEM: String
    /// The server root pinned at enrollment, PEM. Used for `apiAddress` only.
    var rootPEM: String
    var serverName: String
    var apiAddress: String
    var deviceID: String
    var accountID: String
    var deviceURI: String
    var notAfter: Date
    var issuedAt: Date

    /// Half of the certificate's lifetime, as the server computes `renew_after`.
    var renewAfter: Date {
        issuedAt.addingTimeInterval(notAfter.timeIntervalSince(issuedAt) / 2)
    }
}

/// The current credential and, during renewal, the renewal key and the pending credential.
///
/// Renewal is two-phase and crash-safe:
/// 0. The fresh key is written to `renewalKey` *before* its CSR is sent, so a lost response is
///    retried with the same key (NeptoneD replays the same chain for it; any other key gets
///    `409 renewal_pending` until the pending binding activates or lapses).
/// 1. The key and the chain the server issued for it are written to `pending` in one write.
/// 2. The engine switches to `pending`; after the first successful (authenticated) request
///    with it, `pending` becomes `current` (one write) and `pending` is removed.
///
/// A crash at any point leaves the old credential (valid until the new key is first used, or
/// for the 24 h grace period) plus whatever later step was reached, which `Transport` resumes.
struct CredentialStore: Sendable {
    static let currentAccount = StoreAccountRepository.credentialAccount
    static let pendingAccount = StoreAccountRepository.credentialAccount + ".pending"

    let secrets: any SecretStore

    func current() throws -> DeviceCredential? { try read(Self.currentAccount) }
    func pending() throws -> DeviceCredential? { try read(Self.pendingAccount) }

    static let renewalKeyAccount = StoreAccountRepository.credentialAccount + ".renewal-key"

    /// A key generated for renewal whose certificate has not been received yet.
    struct RenewalKey: Codable, Hashable, Sendable {
        var kind: DeviceKeyKind
        var data: Data
        var publicKey: Data
        var createdAt: Date
    }

    /// Set when the server answered `409 renewal_pending` for a key this device did not
    /// create: another copy of the device key renewed. Cleared by re-enrollment.
    static let renewalConflictAccount = StoreAccountRepository.credentialAccount + ".renewal-conflict"

    func renewalConflict() -> Date? {
        guard let data = try? secrets.data(for: Self.renewalConflictAccount),
              let seconds = Double(String(decoding: data, as: UTF8.self)) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    func setRenewalConflict(_ date: Date?) throws {
        try secrets.set(date.map { Data(String($0.timeIntervalSince1970).utf8) }, for: Self.renewalConflictAccount)
    }

    func renewalKey() throws -> RenewalKey? {
        guard let data = try secrets.data(for: Self.renewalKeyAccount) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(RenewalKey.self, from: data)
    }

    func setRenewalKey(_ key: RenewalKey?) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try secrets.set(try key.map { try encoder.encode($0) }, for: Self.renewalKeyAccount)
    }

    func setCurrent(_ credential: DeviceCredential?) throws { try write(credential, Self.currentAccount) }
    func setPending(_ credential: DeviceCredential?) throws { try write(credential, Self.pendingAccount) }

    /// Phase 2 of renewal: the pending credential has been used successfully.
    func promotePending() throws {
        guard let pending = try pending() else { return }
        try setCurrent(pending)
        try setPending(nil)
    }

    func eraseAll() throws {
        try setRenewalConflict(nil)
        try setRenewalKey(nil)
        try setPending(nil)
        try setCurrent(nil)
        try secrets.set(nil, for: Self.mediaPortsAccount)
    }

    static func encode(_ credential: DeviceCredential) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(credential)
    }

    static func decode(_ data: Data) throws -> DeviceCredential {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(DeviceCredential.self, from: data)
    }

    private func read(_ account: String) throws -> DeviceCredential? {
        guard let data = try secrets.data(for: account) else { return nil }
        return try Self.decode(data)
    }

    private func write(_ credential: DeviceCredential?, _ account: String) throws {
        try secrets.set(try credential.map(Self.encode), for: account)
    }
}
