import CryptoKit
import Foundation
import Security

/// Anything that can produce pure ML-DSA-65 signatures (FIPS 204, empty context).
public protocol MLDSA65Signer: Sendable {
    var publicKeyRaw: Data { get }
    func sign(_ message: Data) throws -> Data
    var kind: String { get }
}

/// Software key held by CryptoKit. On device the 32-byte seed is persisted in
/// the Keychain (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly).
public struct SoftwareMLDSA65Key: MLDSA65Signer {
    public let key: MLDSA65.PrivateKey
    public init() throws { key = try MLDSA65.PrivateKey() }
    public init(seed: Data) throws { key = try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil) }
    public var publicKeyRaw: Data { key.publicKey.rawRepresentation }
    public func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
    public var kind: String { "CryptoKit.MLDSA65 (software)" }
}

/// Secure Enclave key: the private key never leaves the SEP; dataRepresentation
/// is an opaque, device-bound blob that is safe to persist in the Keychain.
public struct SecureEnclaveMLDSA65Key: MLDSA65Signer {
    public let key: SecureEnclave.MLDSA65.PrivateKey
    public init() throws {
        key = try SecureEnclave.MLDSA65.PrivateKey()
    }
    public init(dataRepresentation: Data) throws {
        key = try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: dataRepresentation)
    }
    public var publicKeyRaw: Data { key.publicKey.rawRepresentation }
    public func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
    public var kind: String { "SecureEnclave.MLDSA65" }
}

public enum DeviceKeyStore {
    /// Creates the best available device key: Secure Enclave when present,
    /// otherwise a software key (simulator, or devices without SEP support).
    public static func makeKey() throws -> any MLDSA65Signer {
        if SecureEnclave.isAvailable, let k = try? SecureEnclaveMLDSA65Key() { return k }
        return try SoftwareMLDSA65Key()
    }

    /// Stores opaque key material (SEP blob or software seed) as a generic password item.
    public static func save(_ blob: Data, account: String) -> OSStatus {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "app.neptone.device-key",
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = blob
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil)
    }

    public static func load(account: String) -> (OSStatus, Data?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "app.neptone.device-key",
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true]
        var out: CFTypeRef?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        return (s, out as? Data)
    }
}

/// PKCS#10 CertificationRequest signed with ML-DSA-65, matching what
/// neptone-pki's `csr` command produces (empty subject, one URI SAN in an
/// extensionRequest attribute, no algorithm parameters).
public enum CSRBuilder {
    public static func deviceCSR(uri: String, signer: any MLDSA65Signer) throws -> Data {
        let alg = DER.sequence(DER.oid(OID.mlDSA65)) // parameters absent
        let spki = DER.sequence(alg, DER.bitString([UInt8](signer.publicKeyRaw)))
        let generalNames = DER.sequence(DER.tlv(0x86, Array(uri.utf8))) // [6] IMPLICIT IA5String
        let san = DER.sequence(DER.oid(OID.subjectAltName), DER.octetString(generalNames))
        let extReq = DER.sequence(DER.oid(OID.extensionRequest), DER.set(DER.sequence(san)))
        let attributes = DER.tlv(0xa0, extReq)
        let info = DER.sequence(DER.integer(0), DER.sequence(), spki, attributes)
        let sig = try signer.sign(Data(info))
        return Data(DER.sequence(info, alg, DER.bitString([UInt8](sig))))
    }

    public static func pem(_ der: Data, type: String) -> String {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(type)-----\n\(b64)\n-----END \(type)-----\n"
    }

    public static func derBlocks(fromPEM pem: String) -> [Data] {
        var out: [Data] = []
        var cur: String?
        for line in pem.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("-----BEGIN") { cur = "" } else if line.hasPrefix("-----END") {
                if let c = cur, let d = Data(base64Encoded: c) { out.append(d) }
                cur = nil
            } else if cur != nil { cur! += line }
        }
        return out
    }
}

/// Our own ML-DSA-65 signature check of `child` by `issuer` with CryptoKit —
/// the building block for app-side path validation (Security.framework cannot
/// do it: there is no ML-DSA SecKey type).
public enum MLDSAPath {
    public static func verify(child: Data, issuer: Data) throws -> Bool {
        let c = try CertificateParts(der: child)
        let i = try CertificateParts(der: issuer)
        guard c.signatureAlgorithmOID == DER.oid(OID.mlDSA65),
              i.spkiAlgorithmOID == DER.oid(OID.mlDSA65) else { return false }
        let pub = try MLDSA65.PublicKey(rawRepresentation: Data(i.subjectPublicKey))
        return pub.isValidSignature(Data(c.signature), for: Data(c.tbs))
    }
}
