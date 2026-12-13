import CryptoKit
import Foundation
import Network
import Security
import XCTest
@testable import PQCTransportSpike

/// Q1/Q2: can Apple's own TLS stack (URLSession, Network.framework) speak the
/// NeptoneD profile? These tests record what actually happens; assertions pin
/// the observed behaviour so a future iOS that changes it makes the test fail.
final class Q1Q2SystemTLSTests: XCTestCase {

    final class Delegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let label: String
        let anchors: [SecCertificate]
        let acceptAnyway: Bool
        let identity: URLCredential?
        var events: [String] = []
        init(label: String, anchors: [SecCertificate], acceptAnyway: Bool, identity: URLCredential? = nil) {
            self.label = label; self.anchors = anchors; self.acceptAnyway = acceptAnyway; self.identity = identity
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            let m = challenge.protectionSpace.authenticationMethod
            if m == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust {
                let chain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
                let keys = chain.map { SecCertificateCopyKey($0) == nil ? "nil" : "ok" }
                SecTrustSetAnchorCertificates(trust, anchors as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
                var err: CFError?
                let ok = SecTrustEvaluateWithError(trust, &err)
                events.append("serverTrust challenge: chain=\(chain.count) SecCertificateCopyKey=\(keys) SecTrustEvaluateWithError=\(ok) err=\(err.map { CFErrorCopyDescription($0) as String? ?? "" } ?? "nil")")
                return (ok || acceptAnyway) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
            }
            if m == NSURLAuthenticationMethodClientCertificate {
                events.append("clientCertificate challenge: distinguishedNames=\(challenge.protectionSpace.distinguishedNames?.count ?? -1) presenting=\(identity != nil)")
                return identity.map { (.useCredential, $0) } ?? (.performDefaultHandling, nil)
            }
            return (.performDefaultHandling, nil)
        }
    }

    @discardableResult
    func urlSessionAttempt(_ label: String, port: Int, mode: String, anchors: [SecCertificate], acceptAnyway: Bool, identity: URLCredential? = nil) async -> (Bool, String) {
        let mark = Spike.serverLogMark()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.tlsMinimumSupportedProtocolVersion = .TLSv13
        cfg.tlsMaximumSupportedProtocolVersion = .TLSv13
        let d = Delegate(label: label, anchors: anchors, acceptAnyway: acceptAnyway, identity: identity)
        let s = URLSession(configuration: cfg, delegate: d, delegateQueue: nil)
        defer { s.invalidateAndCancel() }
        var result: (Bool, String)
        do {
            let (data, resp) = try await s.data(from: URL(string: "https://localhost:\(port)/api/hello")!)
            result = (true, "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1) \(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
        } catch {
            result = (false, Spike.describe(error))
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        Spike.log("\(label) URLSession -> \(result.0 ? "SUCCESS" : "FAILED"): \(result.1)")
        for e in d.events { Spike.log("\(label)   delegate: \(e)") }
        Spike.logServer(since: mark, mode: mode, label: label)
        return result
    }

    func testQ1a_URLSession_MLDSAServerChain_cannotHandshake() async throws {
        let anchor = try XCTUnwrap(Spike.cert("pki/server-ca/ca.pem"))
        // probe: ML-DSA-65 server cert, any group, client cert optional, no policy.
        // acceptAnyway=true: even if trust evaluation fails we would accept, so
        // any failure is the TLS stack itself.
        let (ok, detail) = await urlSessionAttempt("Q1a[probe ML-DSA server]", port: Spike.probe, mode: "probe", anchors: [anchor], acceptAnyway: true)
        XCTAssertFalse(ok, "If this passes, iOS learned mldsa65 in TLS — re-evaluate the system-stack path! \(detail)")
    }

    func testQ1b_URLSession_negotiatesHybridWhenServerForcesIt() async throws {
        let anchor = try XCTUnwrap(Spike.cert("pki/weak-ecdsa-ca.pem"))
        // weak-cert: ECDSA chain but X25519MLKEM768 is the ONLY group the server accepts.
        let (ok, detail) = await urlSessionAttempt("Q1b[ECDSA chain, X25519MLKEM768-only server]", port: Spike.weakCert, mode: "weak-cert", anchors: [anchor], acceptAnyway: false)
        XCTAssertTrue(ok, detail)
        XCTAssertTrue(detail.contains("X25519MLKEM768"), detail)
    }

    func testQ1c_URLSession_silentlyFallsBackToClassicalKEX() async throws {
        let anchor = try XCTUnwrap(Spike.cert("pki/weak-ecdsa-ca.pem"))
        // classic: X25519 only. A client that could be restricted to the hybrid group would fail here.
        let (ok, detail) = await urlSessionAttempt("Q1c[classic X25519-only server]", port: Spike.classic, mode: "classic", anchors: [anchor], acceptAnyway: false)
        XCTAssertTrue(ok, "URLSession has no API to restrict groups, so it is expected to connect: \(detail)")
        XCTAssertTrue(detail.contains("\"group\":\"X25519\""), detail)
    }

    func testQ1d_SecTrust_MLDSAChainWithAnchor() throws {
        let leaf = try XCTUnwrap(Spike.cert("pki/server/cert.pem"), "SecCertificateCreateWithData rejected the ML-DSA leaf")
        let root = try XCTUnwrap(Spike.cert("pki/server-ca/ca.pem"))
        Spike.log("Q1d SecCertificateCreateWithData(ML-DSA leaf)=ok summary=\(SecCertificateCopySubjectSummary(leaf) as String? ?? "nil")")
        let key = SecCertificateCopyKey(leaf)
        Spike.log("Q1d SecCertificateCopyKey(ML-DSA leaf)=\(key == nil ? "nil (no SecKey type for ML-DSA)" : "\(key!)")")
        for (name, policy) in [("SSL(localhost)", SecPolicyCreateSSL(true, "localhost" as CFString)), ("BasicX509", SecPolicyCreateBasicX509())] {
            var trust: SecTrust?
            XCTAssertEqual(SecTrustCreateWithCertificates([leaf, root] as CFArray, policy, &trust), errSecSuccess)
            SecTrustSetAnchorCertificates(trust!, [root] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust!, true)
            var err: CFError?
            let ok = SecTrustEvaluateWithError(trust!, &err)
            let e = err.map { "\(CFErrorGetDomain($0) as String) \(CFErrorGetCode($0)) \(CFErrorCopyDescription($0) as String? ?? "")" } ?? "nil"
            Spike.log("Q1d SecTrustEvaluateWithError(ML-DSA chain, anchor=server CA, policy=\(name)) -> \(ok) error=\(e)")
            XCTAssertFalse(ok, "SecTrust now validates ML-DSA chains — update RESULT.md")
        }
        // Our own path check with CryptoKit works on the same bytes.
        let ok = try MLDSAPath.verify(child: Spike.der("pki/server/cert.pem")[0], issuer: Spike.der("pki/server-ca/ca.pem")[0])
        Spike.log("Q1d own ML-DSA-65 signature check (CryptoKit MLDSA65.PublicKey.isValidSignature over TBS) -> \(ok)")
        XCTAssertTrue(ok)
    }

    // MARK: Network.framework

    func nwAttempt(_ label: String, port: Int, mode: String) async -> String {
        let mark = Spike.serverLogMark()
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(sec, false)
        sec_protocol_options_set_tls_resumption_enabled(sec, false)
        sec_protocol_options_add_tls_application_protocol(sec, "http/1.1")
        sec_protocol_options_set_tls_server_name(sec, "localhost")
        let verifyLog = LockedStrings()
        let serverRoot = Spike.der("pki/server-ca/ca.pem").first
        sec_protocol_options_set_verify_block(sec, { metadata, trust, complete in
            let t = sec_trust_copy_ref(trust).takeRetainedValue()
            let chain = (SecTrustCopyCertificateChain(t) as? [SecCertificate]) ?? []
            var own = "n/a"
            if chain.count >= 1, let root = serverRoot {
                own = String((try? MLDSAPath.verify(child: SecCertificateCopyData(chain[0]) as Data, issuer: root)) ?? false)
            }
            var sigs: [UInt16] = []
            _ = sec_protocol_metadata_access_supported_signature_algorithms(metadata) { sigs.append($0) }
            verifyLog.append("verify block called: chain=\(chain.count) ownMLDSACheck=\(own) peerSigAlgs=\(sigs.map { String(format: "0x%04x", $0) })")
            complete(true) // accept anything: isolate handshake capability from trust policy
        }, .global())
        let params = NWParameters(tls: tls)
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: params)
        let states = LockedStrings()
        let done = DispatchSemaphore(value: 0)
        let once = LockedFlag()
        conn.stateUpdateHandler = { st in
            states.append("\(st)")
            switch st {
            case .ready:
                if let m = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
                    let md = m.securityProtocolMetadata
                    let v = sec_protocol_metadata_get_negotiated_tls_protocol_version(md)
                    let cs = sec_protocol_metadata_get_negotiated_tls_ciphersuite(md)
                    states.append("metadata: version=0x\(String(v.rawValue, radix: 16)) ciphersuite=0x\(String(cs.rawValue, radix: 16)) (no public accessor for the key-exchange group)")
                }
                if once.set() { done.signal() }
            case .failed, .cancelled, .waiting:
                if once.set() { done.signal() }
            default: break
            }
        }
        conn.start(queue: .global())
        _ = await Task.detached { done.wait(timeout: .now() + 10) }.value
        conn.cancel()
        try? await Task.sleep(nanoseconds: 200_000_000)
        let summary = states.all.joined(separator: " -> ")
        Spike.log("\(label) NWConnection states: \(summary)")
        for v in verifyLog.all { Spike.log("\(label)   \(v)") }
        Spike.logServer(since: mark, mode: mode, label: label)
        return summary
    }

    func testQ1e_NWConnection_MLDSAServer() async {
        let s = await nwAttempt("Q1e[NW probe ML-DSA server]", port: Spike.probe, mode: "probe")
        XCTAssertFalse(s.contains("ready"), s)
    }

    func testQ1f_NWConnection_classicServer_noGroupControl() async {
        let s = await nwAttempt("Q1f[NW classic X25519-only]", port: Spike.classic, mode: "classic")
        XCTAssertTrue(s.contains("ready"), s)
    }

    func testQ1g_NWConnection_hybridOnlyServer() async {
        let s = await nwAttempt("Q1g[NW ECDSA, X25519MLKEM768-only]", port: Spike.weakCert, mode: "weak-cert")
        XCTAssertTrue(s.contains("ready"), s)
    }

    // MARK: Q2 client identity

    func testQ2a_SecurityFramework_MLDSAKeys() throws {
        let k = try SoftwareMLDSA65Key()
        // There is no kSecAttrKeyType for ML-DSA in the iOS 27.2 SDK; try the
        // plausible spellings anyway and record what Security.framework says.
        for t in ["ML-DSA-65", "mldsa65", "MLDSA65", "105"] {
            var err: Unmanaged<CFError>?
            let attrs: [String: Any] = [kSecAttrKeyType as String: t, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
            let key = SecKeyCreateWithData(k.publicKeyRaw as CFData, attrs as CFDictionary, &err)
            Spike.log("Q2a SecKeyCreateWithData(rawML-DSA-65 pub, kSecAttrKeyType=\"\(t)\") -> \(key == nil ? "nil" : "KEY") err=\(err.map { CFErrorCopyDescription($0.takeRetainedValue()) as String? ?? "" } ?? "nil")")
            var gerr: Unmanaged<CFError>?
            let gen = SecKeyCreateRandomKey([kSecAttrKeyType as String: t, kSecAttrKeySizeInBits as String: 1952 * 8] as CFDictionary, &gerr)
            Spike.log("Q2a SecKeyCreateRandomKey(kSecAttrKeyType=\"\(t)\") -> \(gen == nil ? "nil" : "KEY") err=\(gerr.map { CFErrorCopyDescription($0.takeRetainedValue()) as String? ?? "" } ?? "nil")")
            XCTAssertNil(key)
        }
    }

    func importP12() -> (OSStatus, SecIdentity?) {
        guard let p12 = try? Data(contentsOf: Spike.file("pki/client-go/client.p12")) else { return (errSecIO, nil) }
        var items: CFArray?
        let st = SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: "spike-test"] as CFDictionary, &items)
        let dicts = (items as? [[String: Any]]) ?? []
        let ident = dicts.first?[kSecImportItemIdentity as String].map { $0 as! SecIdentity }
        return (st, ident)
    }

    func testQ2b_PKCS12Import_MLDSAIdentity() async throws {
        let (st, ident) = importP12()
        let msg = SecCopyErrorMessageString(st, nil) as String? ?? ""
        Spike.log("Q2b SecPKCS12Import(ML-DSA-65 key+cert, built by OpenSSL 4.1) -> OSStatus \(st) \"\(msg)\" identity=\(ident == nil ? "nil" : "present")")
        if let ident {
            var key: SecKey?
            let ks = SecIdentityCopyPrivateKey(ident, &key)
            Spike.log("Q2b SecIdentityCopyPrivateKey -> \(ks) key=\(key.map { "\($0)" } ?? "nil")")
            // Try presenting it to the strict server anyway.
            let anchor = try XCTUnwrap(Spike.cert("pki/server-ca/ca.pem"))
            await urlSessionAttempt("Q2b[strict with p12 identity]", port: Spike.strict, mode: "strict", anchors: [anchor], acceptAnyway: true,
                                    identity: URLCredential(identity: ident, certificates: nil, persistence: .forSession))
        }
    }

    func testQ2c_URLSession_strictServer() async throws {
        let anchor = try XCTUnwrap(Spike.cert("pki/server-ca/ca.pem"))
        let (ok, _) = await urlSessionAttempt("Q2c[strict, no identity]", port: Spike.strict, mode: "strict", anchors: [anchor], acceptAnyway: true)
        XCTAssertFalse(ok)
    }
}

final class LockedStrings: @unchecked Sendable {
    private let l = NSLock(); private var v: [String] = []
    func append(_ s: String) { l.lock(); v.append(s); l.unlock() }
    var all: [String] { l.lock(); defer { l.unlock() }; return v }
}

final class LockedFlag: @unchecked Sendable {
    private let l = NSLock(); private var v = false
    func set() -> Bool { l.lock(); defer { l.unlock() }; if v { return false }; v = true; return true }
}
