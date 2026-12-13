import CryptoKit
import Foundation
import Security

/// The device's ML-DSA-65 identity key. Signs TLS CertificateVerify messages (called from Go
/// threads through the engine's callback) and certificate requests. Pure ML-DSA-65 with an
/// empty context, which is what NeptoneD verifies.
protocol DeviceKey: Sendable {
    var kind: DeviceKeyKind { get }
    /// Raw ML-DSA-65 public key (1952 bytes).
    var publicKeyRaw: Data { get }
    /// What to store to reload this key: a Secure Enclave blob (only usable by this device's
    /// Secure Enclave) or a software key's 32-byte seed.
    var persistentRepresentation: Data { get }
    func sign(_ message: Data) throws -> Data
}

enum DeviceKeyKind: String, Codable, Sendable {
    case secureEnclave
    case software
}

struct SecureEnclaveDeviceKey: DeviceKey {
    let key: SecureEnclave.MLDSA65.PrivateKey
    var kind: DeviceKeyKind { .secureEnclave }
    var publicKeyRaw: Data { key.publicKey.rawRepresentation }
    var persistentRepresentation: Data { key.dataRepresentation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
}

struct SoftwareDeviceKey: DeviceKey {
    let key: MLDSA65.PrivateKey
    var kind: DeviceKeyKind { .software }
    var publicKeyRaw: Data { key.publicKey.rawRepresentation }
    var persistentRepresentation: Data { key.seedRepresentation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
}

enum DeviceKeyError: Error, Equatable {
    case unusable(String)
}

/// Creates and reloads device keys. Prefers the Secure Enclave; falls back to a CryptoKit
/// software key (kept only in the Keychain, this-device-only) when the Secure Enclave is
/// unavailable or refuses to create a key.
protocol DeviceKeyFactory: Sendable {
    func makeKey() throws -> any DeviceKey
    func load(kind: DeviceKeyKind, representation: Data) throws -> any DeviceKey
}

struct SystemDeviceKeyFactory: DeviceKeyFactory {
    /// Lets tests force the software path.
    var allowSecureEnclave = true

    func makeKey() throws -> any DeviceKey {
        if allowSecureEnclave, SecureEnclave.isAvailable {
            do {
                // No user presence: the key must sign for background reconnects and lock-screen
                // playback. Usable after first unlock, never migrated to another device.
                var error: Unmanaged<CFError>?
                guard let access = SecAccessControlCreateWithFlags(
                    nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &error
                ) else { throw DeviceKeyError.unusable("access control: \(String(describing: error?.takeRetainedValue()))") }
                return SecureEnclaveDeviceKey(key: try SecureEnclave.MLDSA65.PrivateKey(accessControl: access))
            } catch {
                // Fall through to software; the credential records which kind it is.
            }
        }
        return SoftwareDeviceKey(key: try MLDSA65.PrivateKey())
    }

    func load(kind: DeviceKeyKind, representation: Data) throws -> any DeviceKey {
        switch kind {
        case .secureEnclave:
            return SecureEnclaveDeviceKey(key: try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: representation))
        case .software:
            return SoftwareDeviceKey(key: try MLDSA65.PrivateKey(seedRepresentation: representation, publicKey: nil))
        }
    }
}
