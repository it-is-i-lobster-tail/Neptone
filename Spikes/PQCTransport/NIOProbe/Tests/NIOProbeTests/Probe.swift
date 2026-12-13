import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import XCTest

/// Option (b): can swift-nio-ssl's vendored BoringSSL speak the NeptoneD
/// profile, with the device key kept in CryptoKit via NIOSSLCustomPrivateKey?
/// Run: SPIKE_OUT=<out dir> swift test   (spike-server must be running)
final class NIOProbeTests: XCTestCase {
    static let mldsa65 = SignatureAlgorithm(rawValue: 0x0905)
    let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SPIKE_OUT"] ?? "../out")
    let base = Int(ProcessInfo.processInfo.environment["SPIKE_BASE_PORT"] ?? "8440")!

    struct CryptoKitKey: NIOSSLCustomPrivateKey, Hashable {
        let id = UUID()
        let key: MLDSA65.PrivateKey
        static func == (a: Self, b: Self) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
        var signatureAlgorithms: [SignatureAlgorithm] { [NIOProbeTests.mldsa65] }
        func decrypt(channel: Channel, data: ByteBuffer) -> EventLoopFuture<ByteBuffer> {
            channel.eventLoop.makeFailedFuture(NIOSSLError.failedToLoadPrivateKey)
        }
        func sign(channel: Channel, algorithm: SignatureAlgorithm, data: ByteBuffer) -> EventLoopFuture<ByteBuffer> {
            guard algorithm == NIOProbeTests.mldsa65 else {
                return channel.eventLoop.makeFailedFuture(NIOSSLError.failedToLoadPrivateKey)
            }
            do {
                // BoringSSL hands ML-DSA the full message (no pre-hash).
                let sig = try key.signature(for: Data(data.readableBytesView))
                print("SPIKE NIO custom key asked to sign \(data.readableBytes) B with 0x\(String(algorithm.rawValue, radix: 16)) -> \(sig.count) B")
                return channel.eventLoop.makeSucceededFuture(ByteBuffer(bytes: sig))
            } catch { return channel.eventLoop.makeFailedFuture(error) }
        }
    }

    final class Collect: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        var data = ""
        let done: EventLoopPromise<String>
        init(_ p: EventLoopPromise<String>) { done = p }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var b = unwrapInboundIn(data); self.data += b.readString(length: b.readableBytes) ?? ""
            if self.data.contains("}\n") { done.succeed(self.data) }
        }
        var failed: Error?
        func errorCaught(context: ChannelHandlerContext, error: Error) { failed = error; done.fail(error); context.close(promise: nil) }
        func channelInactive(context: ChannelHandlerContext) { if failed == nil { done.succeed(data) } }
    }

    func enroll(_ key: MLDSA65.PrivateKey) async throws -> [UInt8] {
        // Reuse the spike's CSR format: build it with the Swift side's helper copy.
        let csr = try MiniCSR.make(uri: "urn:neptone:device:nio-probe", key: key)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(base)/enroll?name=urn:neptone:device:nio-probe")!)
        req.httpMethod = "POST"; req.httpBody = csr
        let (d, _) = try await URLSession.shared.data(for: req)
        return try NIOSSLCertificate.fromPEMBytes(Array(d))[0].toDERBytes()
    }

    func attempt(port: Int, key: MLDSA65.PrivateKey, leafDER: [UInt8], label: String) async -> String {
        var cfg = TLSConfiguration.makeClientConfiguration()
        cfg.minimumTLSVersion = .tlsv13
        cfg.maximumTLSVersion = .tlsv13
        cfg.curves = [.x25519_MLKEM768]
        cfg.verifySignatureAlgorithms = [Self.mldsa65]
        cfg.signingSignatureAlgorithms = [Self.mldsa65]
        cfg.applicationProtocols = ["http/1.1"]
        cfg.trustRoots = .certificates(try! NIOSSLCertificate.fromPEMFile(out.appendingPathComponent("pki/server-ca/ca.pem").path))
        cfg.certificateChain = [.certificate(try! NIOSSLCertificate(bytes: leafDER, format: .der))]
        cfg.privateKey = .privateKey(NIOSSLPrivateKey(customPrivateKey: CryptoKitKey(key: key)))
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        do {
            let ctx = try NIOSSLContext(configuration: cfg)
            let promise = group.next().makePromise(of: String.self)
            let t0 = Date()
            let ch = try await ClientBootstrap(group: group).channelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    try ch.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: ctx, serverHostname: "localhost"))
                    try ch.pipeline.syncOperations.addHandler(Collect(promise))
                }
            }.connect(host: "127.0.0.1", port: port).get()
            do {
                try await ch.writeAndFlush(ByteBuffer(string: "GET /api/hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")).get()
            } catch {
                // The handshake error itself arrives via errorCaught -> promise.
                do { _ = try await promise.futureResult.get() } catch let hs { throw hs }
                throw error
            }
            let resp = try await promise.futureResult.get()
            let ms = Date().timeIntervalSince(t0) * 1000
            try? await ch.close().get()
            let body = resp.split(separator: "\r\n\r\n").last.map(String.init) ?? resp
            return String(format: "OK in %.1f ms: %@", ms, body.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return "FAILED: \(error)"
        }
    }

    func testNIOSSLStrictProfile() async throws {
        let key = try MLDSA65.PrivateKey()
        let leaf = try await enroll(key)
        for (label, port) in [("strict", base + 3), ("weak-kex", base + 4), ("weak-cert", base + 5), ("wrong-ca", base + 6), ("classic", base + 8)] {
            let r = await attempt(port: port, key: key, leafDER: leaf, label: label)
            print("SPIKE NIO[\(label)] \(r)")
            if label == "strict" { XCTAssertTrue(r.hasPrefix("OK"), r) } else { XCTAssertTrue(r.hasPrefix("FAILED"), r) }
        }
    }
}

/// Minimal PKCS#10 for ML-DSA-65 (same structure as the main spike's CSRBuilder).
enum MiniCSR {
    static func len(_ n: Int) -> [UInt8] { n < 0x80 ? [UInt8(n)] : n < 0x100 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 0xff)] }
    static func tlv(_ t: UInt8, _ c: [UInt8]) -> [UInt8] { [t] + len(c.count) + c }
    static let oidMLDSA65: [UInt8] = [0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12]
    static let oidExtReq: [UInt8] = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x0e]
    static let oidSAN: [UInt8] = [0x06, 0x03, 0x55, 0x1d, 0x11]
    static func make(uri: String, key: MLDSA65.PrivateKey) throws -> Data {
        let alg = tlv(0x30, oidMLDSA65)
        let spki = tlv(0x30, alg + tlv(0x03, [0] + [UInt8](key.publicKey.rawRepresentation)))
        let san = tlv(0x30, oidSAN + tlv(0x04, tlv(0x30, tlv(0x86, Array(uri.utf8)))))
        let attrs = tlv(0xa0, tlv(0x30, oidExtReq + tlv(0x31, tlv(0x30, san))))
        let info = tlv(0x30, [0x02, 0x01, 0x00] + tlv(0x30, []) + spki + attrs)
        let sig = try key.signature(for: Data(info))
        let der = tlv(0x30, info + alg + tlv(0x03, [0] + [UInt8](sig)))
        return Data("-----BEGIN CERTIFICATE REQUEST-----\n\(Data(der).base64EncodedString(options: .lineLength64Characters))\n-----END CERTIFICATE REQUEST-----\n".utf8)
    }
}
