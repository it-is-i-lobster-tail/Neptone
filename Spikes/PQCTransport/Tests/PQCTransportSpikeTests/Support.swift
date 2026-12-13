import CryptoKit
import Foundation
import Security
import XCTest
@testable import PQCTransportSpike

/// Shared environment for spike tests. run-spike.sh forwards SPIKE_OUT and
/// SPIKE_BASE_PORT via TEST_RUNNER_* variables; the simulator can read the
/// Mac's filesystem, so tests read certs, media and the server log directly.
enum Spike {
    static let env = ProcessInfo.processInfo.environment
    static let out = URL(fileURLWithPath: env["SPIKE_OUT"] ?? "/tmp/spike-out")
    static let base = Int(env["SPIKE_BASE_PORT"] ?? "8440")!
    static var enrollPort: Int { base }
    static var strict: Int { base + 3 }
    static var weakKex: Int { base + 4 }
    static var weakCert: Int { base + 5 }
    static var wrongCA: Int { base + 6 }
    static var probe: Int { base + 7 }
    static var classic: Int { base + 8 }

    static func file(_ rel: String) -> URL { out.appendingPathComponent(rel) }
    static func text(_ rel: String) -> String { (try? String(contentsOf: file(rel), encoding: .utf8)) ?? "" }
    static func der(_ rel: String) -> [Data] { CSRBuilder.derBlocks(fromPEM: text(rel)) }
    static func cert(_ rel: String) -> SecCertificate? { der(rel).first.flatMap { SecCertificateCreateWithData(nil, $0 as CFData) } }

    static let resultsLock = NSLock()
    /// Every finding is printed with a SPIKE prefix and appended to out/spike-results.log.
    static func log(_ s: String) {
        let line = "SPIKE \(s)"
        print(line)
        resultsLock.lock(); defer { resultsLock.unlock() }
        let url = file("spike-results.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        } else {
            try? Data((line + "\n").utf8).write(to: url)
        }
    }

    /// Server log lines for `mode` written after `mark` (byte offset).
    static func serverLogMark() -> Int { (try? Data(contentsOf: file("server.log")).count) ?? 0 }
    static func serverLines(since mark: Int, mode: String) -> [String] {
        guard let d = try? Data(contentsOf: file("server.log")), d.count >= mark else { return [] }
        return String(decoding: d[mark...], as: UTF8.self).split(separator: "\n").map(String.init).filter { $0.contains("[\(mode)]") }
    }
    static func logServer(since mark: Int, mode: String, label: String) {
        for l in serverLines(since: mark, mode: mode) where !l.contains("GET /") {
            log("\(label) server-log: \(l)")
        }
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var parts = ["\(ns.domain) \(ns.code)"]
        if let s = ns.userInfo["_kCFStreamErrorCodeKey"] { parts.append("_kCFStreamErrorCodeKey=\(s)") }
        if let s = ns.userInfo["_kCFStreamErrorDomainKey"] { parts.append("_kCFStreamErrorDomainKey=\(s)") }
        if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying=\(u.domain) \(u.code)")
            if let s = u.userInfo["_kCFStreamErrorCodeKey"] { parts.append("u._kCFStreamErrorCodeKey=\(s)") }
        }
        parts.append("\"\(ns.localizedDescription)\"")
        return parts.joined(separator: " ")
    }

    // MARK: enrollment

    /// Builds a CSR with `signer`, has the real neptone-pki sign it (spike-only
    /// plain-HTTP bridge on 127.0.0.1) and returns the issued leaf DER.
    static func enroll(_ signer: any MLDSA65Signer, label: String) async throws -> Data {
        let uri = "urn:neptone:device:\(label)"
        let csr = try CSRBuilder.deviceCSR(uri: uri, signer: signer)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(enrollPort)/enroll?name=\(uri)&hours=24")!)
        req.httpMethod = "POST"
        req.httpBody = Data(CSRBuilder.pem(csr, type: "CERTIFICATE REQUEST").utf8)
        let (d, r) = try await URLSession.shared.data(for: req)
        let body = String(decoding: d, as: UTF8.self)
        guard (r as? HTTPURLResponse)?.statusCode == 200, let leaf = CSRBuilder.derBlocks(fromPEM: body).first else {
            throw TransportError(description: "enroll failed: \(body)")
        }
        return leaf
    }

    static func sha256Hex(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func wait(_ timeout: TimeInterval, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return cond()
    }
}

/// Process-wide enrolled device identity + transport factory for Go-path tests.
actor DeviceIdentity {
    static let shared = DeviceIdentity()
    private var cached: (any MLDSA65Signer, Data)?

    func get() async throws -> (any MLDSA65Signer, Data) {
        if let c = cached { return c }
        let key = try DeviceKeyStore.makeKey()
        let leaf = try await Spike.enroll(key, label: "sim-spike")
        cached = (key, leaf)
        return (key, leaf)
    }

    func transport(port: Int) async throws -> NeptoneTransport {
        let (key, leaf) = try await get()
        return try NeptoneTransport(.init(upstream: "127.0.0.1:\(port)", serverName: "localhost",
                                          serverRootsPEM: Spike.text("pki/server-ca/ca.pem"),
                                          clientChainDER: [leaf]), signer: key)
    }
}
