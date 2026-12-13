import Foundation
import NeptoneTLSC

/// Box handed to Go as an opaque context pointer; Go calls back into
/// `neptoneSignTrampoline` for every TLS CertificateVerify.
final class SignerBox: @unchecked Sendable {
    let signer: any MLDSA65Signer
    init(_ s: any MLDSA65Signer) { signer = s }
}

private let neptoneSignTrampoline: nt_sign_fn = { ctx, msg, msgLen, sig, sigCap, sigLen in
    guard let ctx, let sig, let sigLen else { return -1 }
    let box = Unmanaged<SignerBox>.fromOpaque(ctx).takeUnretainedValue()
    let message = msg.map { Data(bytes: $0, count: msgLen) } ?? Data()
    guard let s = try? box.signer.sign(message), s.count <= sigCap else { return -2 }
    s.copyBytes(to: sig, count: s.count)
    sigLen.pointee = s.count
    return 0
}

public struct TransportError: Error, CustomStringConvertible {
    public let description: String
}

/// Swift face of the Go transport (NeptoneTLS.xcframework). One instance =
/// one loopback listener on 127.0.0.1:<random port> fronting one upstream.
public final class NeptoneTransport: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var upstream: String          // "127.0.0.1:8443" or "neptone.example:443"
        public var serverName: String        // verified DNS SAN, e.g. "localhost"
        public var serverRootsPEM: String    // pinned private server CA(s)
        public var clientChainDER: [Data]    // device leaf first
        public init(upstream: String, serverName: String, serverRootsPEM: String, clientChainDER: [Data]) {
            self.upstream = upstream; self.serverName = serverName
            self.serverRootsPEM = serverRootsPEM; self.clientChainDER = clientChainDER
        }
    }

    public let port: Int
    public let token: String
    public let startMillis: Double
    private let handle: Int32
    private let box: Unmanaged<SignerBox>

    public init(_ config: Configuration, signer: any MLDSA65Signer) throws {
        let json: [String: Any] = [
            "upstream": config.upstream,
            "server_name": config.serverName,
            "server_roots_pem": config.serverRootsPEM,
            "chain_der": config.clientChainDER.map { $0.base64EncodedString() },
            "public_key": signer.publicKeyRaw.base64EncodedString(),
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let box = Unmanaged.passRetained(SignerBox(signer))
        var out: UnsafeMutablePointer<CChar>?
        let h = String(decoding: data, as: UTF8.self).withCString { cfg in
            NTStart(UnsafeMutablePointer(mutating: cfg), neptoneSignTrampoline, box.toOpaque(), &out)
        }
        let reply = out.map { String(cString: $0) } ?? "{}"
        if let out { NTFree(out) }
        let obj = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] ?? [:]
        guard h > 0, let port = obj["port"] as? Int, let token = obj["token"] as? String else {
            box.release()
            throw TransportError(description: obj["error"] as? String ?? reply)
        }
        self.handle = h
        self.box = box
        self.port = port
        self.token = token
        self.startMillis = obj["start_ms"] as? Double ?? -1
    }

    deinit { stop() }

    private var stopped = false
    public func stop() {
        guard !stopped else { return }
        stopped = true
        NTStop(handle)
        box.release()
    }

    /// Capability URL usable by APIs that cannot set headers (AVPlayer).
    public func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/_t/\(token)\(path.hasPrefix("/") ? path : "/" + path)")!
    }

    /// Plain loopback URL + bearer header, for URLSession callers.
    public func request(_ path: String) -> URLRequest {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return r
    }

    public func closeIdleConnections() { NTCloseIdle(handle) }

    public func stats() async throws -> [String: Any] {
        let (d, _) = try await URLSession.shared.data(for: request("/_neptone/stats"))
        return (try JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
    }

    /// Go's x509.ParseCertificateRequest + CheckSignature, in-process.
    public static func checkCSR(_ der: Data) -> String? {
        var bytes = [UInt8](der)
        guard let p = NTCheckCSR(&bytes, Int32(bytes.count)) else { return nil }
        defer { NTFree(p) }
        return String(cString: p)
    }

    public static var goVersion: String {
        guard let p = NTVersion() else { return "?" }
        defer { NTFree(p) }
        return String(cString: p)
    }
}
