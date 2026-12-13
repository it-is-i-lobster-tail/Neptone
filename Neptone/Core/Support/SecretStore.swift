import Foundation
import Security
import Synchronization

/// Small secrets (device credential, download master key). Never stored in the database.
protocol SecretStore: Sendable {
    func data(for account: String) throws -> Data?
    func set(_ data: Data?, for account: String) throws
}

enum SecretStoreError: Error, Equatable {
    case keychain(OSStatus)
}

/// Generic-password Keychain items, readable after first unlock (so background downloads and
/// lock-screen playback work), bound to this device and never synchronized to iCloud.
struct KeychainSecretStore: SecretStore {
    var service = "com.brendonstanley.Neptone"

    func data(for account: String) throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        return result as? Data
    }

    /// Replaces the item in place with `SecItemUpdate` when it exists, so a crash mid-write
    /// never leaves the account without its secret (delete-then-add could).
    func set(_ data: Data?, for account: String) throws {
        let query = baseQuery(account)
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError.keychain(status) }
            return
        }
        let changes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw SecretStoreError.keychain(updateStatus) }
        var attributes = query
        attributes.merge(changes) { _, new in new }
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
    }
}

final class InMemorySecretStore: SecretStore {
    private let storage = Mutex<[String: Data]>([:])

    func data(for account: String) throws -> Data? { storage.withLock { $0[account] } }
    func set(_ data: Data?, for account: String) throws { storage.withLock { $0[account] = data } }
}
