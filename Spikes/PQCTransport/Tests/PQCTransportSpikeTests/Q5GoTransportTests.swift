import AVFoundation
import CryptoKit
import Foundation
import XCTest
@testable import PQCTransportSpike

/// Q4/Q5: the working path — NeptoneD's Go TLS client in NeptoneTLS.xcframework,
/// device key in CryptoKit/Secure Enclave via signer callback, exposed to the
/// app as a loopback HTTP proxy that URLSession and AVPlayer use unchanged.
final class Q5GoTransportTests: XCTestCase {

    func transport(_ port: Int) async throws -> NeptoneTransport {
        try await DeviceIdentity.shared.transport(port: port)
    }

    func testQ5a_JSONRequest_strictProfile() async throws {
        let (key, _) = try await DeviceIdentity.shared.get()
        let mark = Spike.serverLogMark()
        let t0 = Date()
        let t = try await transport(Spike.strict)
        let started = Date()
        let (d, r) = try await URLSession.shared.data(for: t.request("/api/hello"))
        let firstMs = Date().timeIntervalSince(started) * 1000
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: d) as? [String: Any])
        let tls = json["tls"] as? [String: Any] ?? [:]
        Spike.log("Q5a key=\(key.kind) NTStart=\(String(format: "%.2f", t.startMillis)) ms (incl. Swift init \(String(format: "%.1f", started.timeIntervalSince(t0) * 1000)) ms); first JSON request (cold, incl. handshake) \(String(format: "%.1f", firstMs)) ms; HTTP \((r as? HTTPURLResponse)!.statusCode) body=\(String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines))")
        XCTAssertEqual((r as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(json["device"] as? String, "urn:neptone:device:sim-spike")
        XCTAssertEqual(tls["group"] as? String, "X25519MLKEM768")
        XCTAssertEqual(tls["version"] as? String, "TLS 1.3")
        // Warm request on the kept-alive connection.
        let w0 = Date()
        for _ in 0..<20 { _ = try await URLSession.shared.data(for: t.request("/api/hello")) }
        Spike.log(String(format: "Q5a warm JSON request over kept-alive TLS connection: %.2f ms avg (20 requests)", Date().timeIntervalSince(w0) * 1000 / 20))
        // Wrong / missing token is refused by the loopback proxy.
        var bad = t.request("/api/hello"); bad.setValue("Bearer nope", forHTTPHeaderField: "Authorization")
        let (_, br) = try await URLSession.shared.data(for: bad)
        XCTAssertEqual((br as? HTTPURLResponse)?.statusCode, 403)
        let stats = try await t.stats()
        Spike.log("Q5a transport stats: \(stats)")
        try? await Task.sleep(nanoseconds: 100_000_000)
        for l in Spike.serverLines(since: mark, mode: "strict") where l.contains("handshake") || l.contains("ClientHello") { Spike.log("Q5a server-log: \(l)") }
        t.stop()
    }

    func testQ5b_RangedGET() async throws {
        let t = try await transport(Spike.strict)
        defer { t.stop() }
        let local = try Data(contentsOf: Spike.file("media/aac_lc.m4a"))
        var req = t.request("/media/aac_lc.m4a")
        req.setValue("bytes=1000-65535", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        let h = try XCTUnwrap(r as? HTTPURLResponse)
        Spike.log("Q5b ranged GET bytes=1000-65535 -> HTTP \(h.statusCode) Content-Range=\(h.value(forHTTPHeaderField: "Content-Range") ?? "-") len=\(d.count) matchesFile=\(d == local[1000...65535])")
        XCTAssertEqual(h.statusCode, 206)
        XCTAssertEqual(d, local[1000...65535])
        // Suffix range via capability URL (what AVPlayer uses).
        var r2 = URLRequest(url: t.url("/media/aac_lc.m4a"))
        r2.setValue("bytes=-100", forHTTPHeaderField: "Range")
        let (d2, resp2) = try await URLSession.shared.data(for: r2)
        XCTAssertEqual((resp2 as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(d2, local.suffix(100))
    }

    func refusal(_ label: String, port: Int, mode: String) async throws -> String {
        let mark = Spike.serverLogMark()
        let t = try await transport(port)
        defer { t.stop() }
        let (d, r) = try await URLSession.shared.data(for: t.request("/api/hello"))
        let h = try XCTUnwrap(r as? HTTPURLResponse)
        let err = h.value(forHTTPHeaderField: "X-Neptone-Transport-Error") ?? String(decoding: d, as: UTF8.self)
        try? await Task.sleep(nanoseconds: 150_000_000)
        Spike.log("\(label) -> HTTP \(h.statusCode) transport error: \(err)")
        for l in Spike.serverLines(since: mark, mode: mode) { Spike.log("\(label) server-log: \(l)") }
        XCTAssertEqual(h.statusCode, 502, "client must fail closed")
        return err
    }

    func testQ5c_RefusesClassicalKEX() async throws {
        let e = try await refusal("Q5c[weak-kex: ML-DSA chain, X25519-only server]", port: Spike.weakKex, mode: "weak-kex")
        XCTAssertTrue(e.contains("handshake failure") || e.contains("curve") || e.contains("group"), e)
    }

    func testQ5d_RefusesClassicalECDSAChain() async throws {
        let e = try await refusal("Q5d[weak-cert: ECDSA chain, X25519MLKEM768]", port: Spike.weakCert, mode: "weak-cert")
        XCTAssertFalse(e.isEmpty)
    }

    func testQ5e_RefusesWrongServerCA() async throws {
        let e = try await refusal("Q5e[wrong-ca: ML-DSA chain from unknown CA]", port: Spike.wrongCA, mode: "wrong-ca")
        XCTAssertTrue(e.contains("unknown authority"), e)
    }

    func testQ5f_RefusesClassicServer() async throws {
        _ = try await refusal("Q5f[classic: ECDSA + X25519, TLS1.2 allowed]", port: Spike.classic, mode: "classic")
    }

    func testQ5g_ServerRefusesUnenrolledClient() async throws {
        // A key whose certificate was issued by the *server* CA path is impossible
        // to get here, so use a fresh key with a self-consistent but unknown-CA chain:
        // the Go-fixture cert belongs to the client CA but not to this key -> NTStart refuses;
        // a key with no matching cert at all cannot even start.
        let key = try SoftwareMLDSA65Key()
        do {
            _ = try NeptoneTransport(.init(upstream: "127.0.0.1:\(Spike.strict)", serverName: "localhost",
                                           serverRootsPEM: Spike.text("pki/server-ca/ca.pem"),
                                           clientChainDER: Spike.der("pki/client-go/cert.pem")), signer: key)
            XCTFail("mismatched key/cert accepted")
        } catch {
            Spike.log("Q5g NTStart with cert not matching signer key -> \(error)")
        }
        // Server-side refusal: present a client cert from an unrelated ML-DSA CA (the server CA's leaf, wrong EKU/SAN).
        let goSeed = Spike.der("pki/server/key.pem")[0].suffix(32)
        let serverKeyAsClient = try SoftwareMLDSA65Key(seed: goSeed)
        let mark = Spike.serverLogMark()
        let t = try NeptoneTransport(.init(upstream: "127.0.0.1:\(Spike.strict)", serverName: "localhost",
                                           serverRootsPEM: Spike.text("pki/server-ca/ca.pem"),
                                           clientChainDER: Spike.der("pki/server/cert.pem")), signer: serverKeyAsClient)
        defer { t.stop() }
        let (_, r) = try await URLSession.shared.data(for: t.request("/api/hello"))
        let h = r as! HTTPURLResponse
        try? await Task.sleep(nanoseconds: 150_000_000)
        Spike.log("Q5g client presents server-CA leaf as client cert -> HTTP \(h.statusCode) \(h.value(forHTTPHeaderField: "X-Neptone-Transport-Error") ?? "")")
        for l in Spike.serverLines(since: mark, mode: "strict") { Spike.log("Q5g server-log: \(l)") }
        XCTAssertEqual(h.statusCode, 502)
    }

    // MARK: AVPlayer through the transport

    func testQ5h_AVPlayerPlaybackAndSeekViaTransport() async throws {
        let t = try await transport(Spike.strict)
        defer { t.stop() }
        let mark = Spike.serverLogMark()
        let r = await AudioProbe.playAndSeek(t.url("/media/aac_lc.m4a"))
        let (ok, detail) = (r.ok, r.detail)
        Spike.log("Q5h AVPlayer AAC-LC M4A via loopback->Go TLS (strict): \(ok ? "PASS" : "FAIL") \(detail)")
        let ranges = Spike.serverLines(since: mark, mode: "strict").filter { $0.contains("GET /media") }
        Spike.log("Q5h server saw \(ranges.count) media requests: \(ranges.prefix(6).map { $0.components(separatedBy: "GET ").last ?? "" })")
        XCTAssertTrue(ok, detail)
    }

    func testQ5i_AVPlayerAllFormatsViaTransport() async throws {
        let t = try await transport(Spike.strict)
        defer { t.stop() }
        for f in CodecTests.files {
            let r = await AudioProbe.playAndSeek(t.url("/media/\(f)"))
            Spike.log("Q5i AVPlayer via transport \(f): \(r.ok ? "PLAYS+SEEKS" : "FAIL") \(r.detail)")
        }
    }

    // MARK: Large download with interruption + resume

    final class DLDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        var written: Int64 = 0
        var cancelAt: Int64
        var task: URLSessionDownloadTask?
        var resumeData: Data?
        var finishedFile: URL?
        var error: Error?
        let done = DispatchSemaphore(value: 0)
        var firstByte: Date?
        var start = Date()
        init(cancelAt: Int64) { self.cancelAt = cancelAt }
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData b: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if firstByte == nil { firstByte = Date() }
            written = totalBytesWritten
            if cancelAt > 0 && totalBytesWritten >= cancelAt {
                cancelAt = 0
                downloadTask.cancel { data in self.resumeData = data; self.done.signal() }
            }
        }
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let dst = Spike.file("dl-\(UUID().uuidString).bin")
            try? FileManager.default.moveItem(at: location, to: dst)
            finishedFile = dst
        }
        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error, (error as NSError).code == NSURLErrorCancelled { return }
            self.error = error
            done.signal()
        }
    }

    func testQ5j_200MBDownloadInterruptResume() async throws {
        let size = 200 * 1024 * 1024
        let t = try await transport(Spike.strict)
        defer { t.stop() }
        let mark = Spike.serverLogMark()
        let url = t.url("/large/\(size)?v=1")
        let d = DLDelegate(cancelAt: 80 * 1024 * 1024)
        let s = URLSession(configuration: .ephemeral, delegate: d, delegateQueue: nil)
        defer { s.invalidateAndCancel() }
        let t0 = Date()
        s.downloadTask(with: url).resume()
        _ = await Task.detached { d.done.wait(timeout: .now() + 120) }.value
        let phase1 = Date().timeIntervalSince(t0)
        let cut = d.written
        let resume = try XCTUnwrap(d.resumeData, "no resume data (server must send ETag/Accept-Ranges)")
        Spike.log(String(format: "Q5j interrupted at %.1f MB after %.2f s; resumeData=%d B", Double(cut) / 1048576, phase1, resume.count))
        // Resume: URLSession sends Range + If-Range itself.
        let t1 = Date()
        d.cancelAt = 0
        s.downloadTask(withResumeData: resume).resume()
        _ = await Task.detached { d.done.wait(timeout: .now() + 300) }.value
        let phase2 = Date().timeIntervalSince(t1)
        XCTAssertNil(d.error)
        let file = try XCTUnwrap(d.finishedFile)
        defer { try? FileManager.default.removeItem(at: file) }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let got = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let localHash = try Spike.sha256Hex(file)
        let (sd, _) = try await URLSession.shared.data(from: t.url("/large/\(size)/sha256?v=1"))
        let serverHash = String(decoding: sd, as: UTF8.self)
        let total = phase1 + phase2
        Spike.log(String(format: "Q5j resumed and finished: file=%d B sha256 match=%@; phase2 %.2f s; overall %.1f MB/s (%.0f Mbit/s) through Go TLS + loopback",
                         got, localHash == serverHash ? "YES" : "NO", phase2, Double(size) / 1048576 / total, Double(size) * 8 / 1e6 / total))
        for l in Spike.serverLines(since: mark, mode: "strict") where l.contains("GET /large") && !l.contains("sha256") { Spike.log("Q5j server-log: \(l)") }
        XCTAssertEqual(got, size)
        XCTAssertEqual(localHash, serverHash)
    }

    func testQ5k_IfRangeSemantics() async throws {
        let t = try await transport(Spike.strict)
        defer { t.stop() }
        let size = 1 << 20
        var ok = URLRequest(url: t.url("/large/\(size)?v=1"))
        ok.setValue("bytes=1000-", forHTTPHeaderField: "Range")
        ok.setValue("\"large-\(size)-v1\"", forHTTPHeaderField: "If-Range")
        let (d1, r1) = try await URLSession.shared.data(for: ok)
        var stale = ok
        stale.url = t.url("/large/\(size)?v=2") // content changed -> new ETag
        let (d2, r2) = try await URLSession.shared.data(for: stale)
        let c1 = (r1 as! HTTPURLResponse).statusCode, c2 = (r2 as! HTTPURLResponse).statusCode
        Spike.log("Q5k If-Range matching ETag -> \(c1) (\(d1.count) B); If-Range stale ETag -> \(c2) (\(d2.count) B, full body)")
        XCTAssertEqual(c1, 206); XCTAssertEqual(d1.count, size - 1000)
        XCTAssertEqual(c2, 200); XCTAssertEqual(d2.count, size)
    }

    func testQ5l_HandshakeLatencyAndThroughput() async throws {
        let t = try await transport(Spike.strict)
        defer { t.stop() }
        var e2e: [Double] = []
        for _ in 0..<20 {
            t.closeIdleConnections()
            let s = Date()
            _ = try await URLSession.shared.data(for: t.request("/api/hello"))
            e2e.append(Date().timeIntervalSince(s) * 1000)
        }
        let stats = try await t.stats()
        let hs = (stats["handshake_ms"] as? [Double]) ?? []
        func med(_ a: [Double]) -> Double { let s = a.sorted(); return s.isEmpty ? -1 : s[s.count / 2] }
        Spike.log(String(format: "Q5l fresh-connection request: median %.2f ms (min %.2f, max %.2f) over %d; Go-measured TLS handshake (incl. Swift ML-DSA signing callback): median %.2f ms (min %.2f, max %.2f) over %d handshakes; signatures produced by Swift so far: %@",
                         med(e2e), e2e.min() ?? -1, e2e.max() ?? -1, e2e.count, med(hs), hs.min() ?? -1, hs.max() ?? -1, hs.count, "\(stats["signatures_produced"] ?? "?")"))
        // Throughput on a single kept-alive connection, data task into memory.
        let size = 64 * 1024 * 1024
        let s = Date()
        let (d, _) = try await URLSession.shared.data(from: t.url("/large/\(size)?v=3"))
        let secs = Date().timeIntervalSince(s)
        Spike.log(String(format: "Q5l 64 MB data task via transport: %.2f s = %.1f MB/s (%.0f Mbit/s)", secs, Double(d.count) / 1048576 / secs, Double(d.count) * 8 / 1e6 / secs))
        XCTAssertEqual(d.count, size)
    }
    func testQ5m_200MBDownloadSurvivesUpstreamConnectionLoss() async throws {
        // The server aborts the TLS connection at 120 MB (simulated network loss
        // between phone and NeptoneD). The proxy must surface that as a failed
        // download (not a short "successful" file) and URLSession's own resume
        // (Range + If-Range) must complete it.
        let size = 200 * 1024 * 1024, drop = 120 * 1024 * 1024
        let t = try await transport(Spike.strict)
        defer { t.stop() }
        let mark = Spike.serverLogMark()
        let d = DLDelegate(cancelAt: 0)
        let s = URLSession(configuration: .ephemeral, delegate: d, delegateQueue: nil)
        defer { s.invalidateAndCancel() }
        s.downloadTask(with: t.url("/large/\(size)?v=4&drop=\(drop)")).resume()
        _ = await Task.detached { d.done.wait(timeout: .now() + 120) }.value
        let err = try XCTUnwrap(d.error, "download should fail at the drop point") as NSError
        let resume = err.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        Spike.log("Q5m upstream dropped at \(drop) B -> URLSession error \(Spike.describe(err)); written=\(d.written) B; resumeData=\(resume?.count ?? 0) B")
        let rd = try XCTUnwrap(resume)
        d.error = nil
        s.downloadTask(withResumeData: rd).resume()
        _ = await Task.detached { d.done.wait(timeout: .now() + 300) }.value
        XCTAssertNil(d.error)
        let file = try XCTUnwrap(d.finishedFile)
        defer { try? FileManager.default.removeItem(at: file) }
        let localHash = try Spike.sha256Hex(file)
        let (sd, _) = try await URLSession.shared.data(from: t.url("/large/\(size)/sha256?v=4"))
        Spike.log("Q5m resumed after connection loss: sha256 match=\(localHash == String(decoding: sd, as: UTF8.self))")
        for l in Spike.serverLines(since: mark, mode: "strict") where l.contains("/large/") && !l.contains("sha256") { Spike.log("Q5m server-log: \(l)") }
        XCTAssertEqual(localHash, String(decoding: sd, as: UTF8.self))
    }

    func testQ5n_BaselineThroughputSystemTLSClassic() async throws {
        // Same machine, same server code, but Apple's TLS directly against the
        // classic (ECDSA, X25519) listener: the cost of Go TLS + loopback hop.
        let anchor = try XCTUnwrap(Spike.cert("pki/weak-ecdsa-ca.pem"))
        let del = Q1Q2SystemTLSTests.Delegate(label: "baseline", anchors: [anchor], acceptAnyway: false)
        let s = URLSession(configuration: .ephemeral, delegate: del, delegateQueue: nil)
        defer { s.invalidateAndCancel() }
        let size = 64 * 1024 * 1024
        _ = try await s.data(from: URL(string: "https://localhost:\(Spike.classic)/api/hello")!)
        let t0 = Date()
        let (d, _) = try await s.data(from: URL(string: "https://localhost:\(Spike.classic)/large/\(size)?v=3")!)
        let secs = Date().timeIntervalSince(t0)
        Spike.log(String(format: "Q5n baseline: 64 MB via URLSession + Apple TLS (classic listener, no Go, no loopback hop): %.2f s = %.1f MB/s (%.0f Mbit/s)", secs, Double(d.count) / 1048576 / secs, Double(d.count) * 8 / 1e6 / secs))
        XCTAssertEqual(d.count, size)
    }
}
