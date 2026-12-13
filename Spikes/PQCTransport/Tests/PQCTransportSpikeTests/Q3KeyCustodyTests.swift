import CryptoKit
import Foundation
import Security
import XCTest
@testable import PQCTransportSpike

/// Q3: device key custody — CryptoKit ML-DSA-65, Secure Enclave surface, CSR
/// accepted by NeptoneD's Go code, Keychain persistence.
final class Q3KeyCustodyTests: XCTestCase {

    func testQ3a_CryptoKitMLDSA65() throws {
        let t0 = Date()
        let k = try MLDSA65.PrivateKey()
        let genMs = Date().timeIntervalSince(t0) * 1000
        let msg = Data("TLS 1.3, client CertificateVerify".utf8)
        let s1 = try k.signature(for: msg)
        let s2 = try k.signature(for: msg)
        XCTAssertTrue(k.publicKey.isValidSignature(s1, for: msg))
        XCTAssertTrue(k.publicKey.isValidSignature(s2, for: msg))
        XCTAssertFalse(k.publicKey.isValidSignature(s1, for: msg, context: Data("x".utf8)), "empty context must differ from non-empty")
        let n = 50
        let t1 = Date()
        for _ in 0..<n { _ = try k.signature(for: msg) }
        let signMs = Date().timeIntervalSince(t1) * 1000 / Double(n)
        let t2 = Date()
        for _ in 0..<n { _ = k.publicKey.isValidSignature(s1, for: msg) }
        let verifyMs = Date().timeIntervalSince(t2) * 1000 / Double(n)
        Spike.log(String(format: "Q3a CryptoKit MLDSA65: pub=%d B, sig=%d B, seed=%d B, integrityChecked=%d B, keygen=%.2f ms, sign=%.2f ms, verify=%.2f ms, signatures %@ (same msg twice)",
                         k.publicKey.rawRepresentation.count, s1.count, k.seedRepresentation.count, k.integrityCheckedRepresentation.count, genMs, signMs, verifyMs, s1 == s2 ? "DETERMINISTIC" : "RANDOMIZED/hedged"))
        XCTAssertEqual(k.publicKey.rawRepresentation.count, 1952)
        XCTAssertEqual(s1.count, 3309)
    }

    func testQ3b_GoKeySeedInteroperatesWithCryptoKit() throws {
        // neptone-pki writes RFC 9881 seed-only PKCS#8: OCTET STRING { [0] 32-byte seed }.
        let pkcs8 = try XCTUnwrap(Spike.der("pki/client-go/key.pem").first)
        let seed = pkcs8.suffix(32)
        XCTAssertEqual(Array(pkcs8.dropLast(32).suffix(2)), [0x80, 0x20])
        let k = try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil)
        let leaf = try CertificateParts(der: Spike.der("pki/client-go/cert.pem")[0])
        let same = k.publicKey.rawRepresentation == Data(leaf.subjectPublicKey)
        Spike.log("Q3b Go neptone-pki seed -> CryptoKit MLDSA65.PrivateKey(seedRepresentation:) public key equals Go-issued cert key: \(same)")
        XCTAssertTrue(same)
    }

    func testQ3c_SecureEnclaveMLDSA65Surface() throws {
        Spike.log("Q3c SecureEnclave.isAvailable=\(SecureEnclave.isAvailable) (simulator has no SEP)")
        do {
            let k = try SecureEnclave.MLDSA65.PrivateKey()
            let sig = try k.signature(for: Data("x".utf8))
            Spike.log("Q3c SecureEnclave.MLDSA65.PrivateKey() OK: blob=\(k.dataRepresentation.count) B sig=\(sig.count) B verifies=\(k.publicKey.isValidSignature(sig, for: Data("x".utf8)))")
        } catch {
            Spike.log("Q3c SecureEnclave.MLDSA65.PrivateKey() threw: \(String(reflecting: error)) / \(Spike.describe(error))")
            if SecureEnclave.isAvailable { throw error }
        }
    }

    func testQ3d_CSRAcceptedByGoAndNeptonePKI() async throws {
        let key = try SoftwareMLDSA65Key()
        let uri = "urn:neptone:device:csr-probe"
        let csr = try CSRBuilder.deviceCSR(uri: uri, signer: key)
        let inProcess = NeptoneTransport.checkCSR(csr)
        Spike.log("Q3d CSR (\(csr.count) B DER) -> Go x509.ParseCertificateRequest+CheckSignature in-process (xcframework): \(inProcess ?? "OK")")
        XCTAssertNil(inProcess)
        try? csr.write(to: Spike.file("swift-device-csr.der"))
        let mark = Spike.serverLogMark()
        let leaf = try await Spike.enroll(key, label: "csr-probe")
        for l in Spike.serverLines(since: mark, mode: "enroll") { Spike.log("Q3d server-log: \(l)") }
        let parts = try CertificateParts(der: leaf)
        XCTAssertEqual(Data(parts.subjectPublicKey), key.publicKeyRaw)
        let chained = try MLDSAPath.verify(child: leaf, issuer: Spike.der("pki/client-ca/ca.pem")[0])
        Spike.log("Q3d neptone-pki sign issued a \(leaf.count) B leaf for the Swift key; CryptoKit verifies it against the client CA: \(chained)")
        XCTAssertTrue(chained)
        // Tampered CSR must be rejected by Go.
        var bad = [UInt8](csr); bad[bad.count - 10] ^= 0xff
        let rejected = NeptoneTransport.checkCSR(Data(bad))
        Spike.log("Q3d tampered CSR -> Go: \(rejected ?? "ACCEPTED?!")")
        XCTAssertNotNil(rejected)
    }

    func testQ3e_KeychainPersistence() throws {
        let k = try SoftwareMLDSA65Key()
        let st = DeviceKeyStore.save(k.key.seedRepresentation, account: "spike-test")
        let (ls, data) = DeviceKeyStore.load(account: "spike-test")
        Spike.log("Q3e Keychain generic-password save -> \(st) (\(SecCopyErrorMessageString(st, nil) as String? ?? "")), load -> \(ls), roundtrip=\(data == k.key.seedRepresentation)")
        if st == errSecSuccess {
            let restored = try SoftwareMLDSA65Key(seed: data!)
            XCTAssertEqual(restored.publicKeyRaw, k.publicKeyRaw)
        }
    }
}
