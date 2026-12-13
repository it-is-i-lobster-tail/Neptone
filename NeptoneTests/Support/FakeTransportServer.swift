import Foundation
@testable import Neptone

/// An in-process stand-in for the Go engine plus NeptoneD's account and renewal semantics:
/// which device keys authenticate, renewal with a pending key that activates on first use, and
/// scripted failures. Certificates are opaque strings here; the real chain checks are covered by
/// the Go tests and the simulator integration tests.
final class FakeTransportServer: TransportEngine, LoopbackHTTP, @unchecked Sendable {
    struct State {
        var acceptedKeys: Set<Data> = []
        var pendingKey: Data?
        /// The next this many renewal keys are refused as already in the key history.
        var staleRenewalKeys = 0
        var denied = false
        /// `X-Neptone-Representation-State` answered for transcoded profiles.
        var representationState = "streaming"
        var expired = false
        var renewAfter: Date = .distantFuture
        var renewalAvailable = true
        var renewNotAfter = Date(timeIntervalSince1970: 2_000_000_000)
        var renewDeviceID: String?
        /// Applies the next renewal, then fails the response as if the connection dropped.
        var loseNextRenewalResponse = false
        var renewalPosts: [Data] = []
        var verifyFailure: EngineFailure?
        var enrollFailures: [EngineFailure] = []
        var enrollRequests: [EngineEnrollRequest] = []
        var starts: [(config: EngineConfiguration, key: Data)] = []
        var stops = 0
        var active: (endpoint: EngineEndpoint, key: Data)?
        var nextHandle = 1
        var requests: [String] = []
        var loopbackFailures = 0
        var upstreamFailure: (kind: String, message: String)?
        /// Holds the next first use of a pending key until `releaseStall()`, as a slow
        /// connection would. A pending-key request that arrives meanwhile activates the key,
        /// and the held one is then refused, as NeptoneD refuses the loser of two concurrent
        /// first uses.
        var stallFirstPendingUse = false
        var stalled = false
    }

    private let stall = AsyncStream<Void>.makeStream()
    func releaseStall() { stall.continuation.yield() }

    private let lock = NSLock()
    private var current = State()
    var version: String { "fake" }

    func with<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&current)
    }

    // MARK: TransportEngine

    func enroll(_ request: EngineEnrollRequest) throws(EngineFailure) -> EngineEnrollResult {
        let failure: EngineFailure? = with { s in
            s.enrollRequests.append(request)
            return s.enrollFailures.isEmpty ? nil : s.enrollFailures.removeFirst()
        }
        if let failure { throw failure }
        let key = Data(base64Encoded: request.public_key)!
        with { _ = $0.acceptedKeys.insert(key) }
        return EngineEnrollResult(
            status: 201,
            response: .init(device_id: "dev1", account_id: "acct1", device_uri: "urn:neptone:device:test-phone",
                            certificate_chain_pem: "CHAIN-\(key.prefix(4).base64EncodedString())", server_ca_pem: "ROOT",
                            api_address: request.api_address, server_name: request.server_name, not_after: 1_900_000_000),
            root_pem: "ROOT")
    }

    func start(_ configuration: EngineConfiguration, key: any DeviceKey) throws(EngineFailure) -> EngineEndpoint {
        with { s in
            let endpoint = EngineEndpoint(handle: s.nextHandle, port: configuration.port ?? (40_000 + s.nextHandle),
                                          token: configuration.token ?? "t", notAfter: .distantFuture)
            s.nextHandle += 1
            s.starts.append((configuration, key.publicKeyRaw))
            s.active = (endpoint, key.publicKeyRaw)
            return endpoint
        }
    }

    func stop(_ endpoint: EngineEndpoint) {
        with { s in
            s.stops += 1
            if s.active?.endpoint == endpoint { s.active = nil }
        }
    }

    func closeIdleConnections(_ endpoint: EngineEndpoint) {}

    func verifyIssued(_ request: EngineVerifyRequest) throws(EngineFailure) {
        if let failure = with({ $0.verifyFailure }) { throw failure }
    }

    // MARK: LoopbackHTTP

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let hold = with { s in
            guard s.stallFirstPendingUse, let active = s.active, active.key == s.pendingKey else { return false }
            s.stallFirstPendingUse = false
            s.stalled = true
            return true
        }
        if hold {
            var released = stall.stream.makeAsyncIterator()
            _ = await released.next()
            let lost = with { s in
                s.stalled = false
                return s.pendingKey == nil
            }
            if lost {
                let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "application/json"])!
                return (Data("{\"code\":\"device_denied\",\"request_id\":\"r1\"}".utf8), response)
            }
        }
        let (status, headers, body) = respond(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (body, response)
    }

    func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        throw URLError(.unsupportedURL)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let (body, response) = try await data(for: request)
        let stream = AsyncThrowingStream<Data, any Error> { continuation in
            // Two chunks, to exercise reassembly.
            continuation.yield(body.prefix(body.count / 2))
            continuation.yield(body.dropFirst(body.count / 2))
            continuation.finish()
        }
        return (response, stream)
    }

    private func respond(_ request: URLRequest) -> (Int, [String: String], Data) {
        with { s -> (Int, [String: String], Data) in
            let path = request.url!.path
            s.requests.append("\(request.httpMethod ?? "GET") \(path)")
            if s.loopbackFailures > 0 {
                s.loopbackFailures -= 1
                return (403, ["X-Neptone-Transport-Error": "loopback token refused", "X-Neptone-Transport-Error-Kind": "loopback"], Data())
            }
            guard let active = s.active, request.value(forHTTPHeaderField: "Authorization") == "Bearer \(active.endpoint.token)",
                  request.url!.port == active.endpoint.port else {
                return (403, ["X-Neptone-Transport-Error": "loopback token refused", "X-Neptone-Transport-Error-Kind": "loopback"], Data())
            }
            if path == "/_neptone/health" { return (200, [:], Data("{\"ok\":true}".utf8)) }
            if let upstream = s.upstreamFailure {
                return (502, ["X-Neptone-Transport-Error": upstream.message, "X-Neptone-Transport-Error-Kind": upstream.kind], Data())
            }
            let problem = { (status: Int, code: String) in
                (status, ["Content-Type": "application/json"], Data("{\"code\":\"\(code)\",\"request_id\":\"r1\"}".utf8))
            }
            if s.expired { return problem(403, "device_expired") }
            if s.denied { return problem(403, "device_denied") }
            // First use of the pending key activates it and retires the old one.
            if active.key == s.pendingKey {
                s.acceptedKeys = [active.key]
                s.pendingKey = nil
            }
            guard s.acceptedKeys.contains(active.key) else { return problem(403, "device_denied") }
            switch (request.httpMethod ?? "GET", path) {
            case ("HEAD", "/v1/tracks/t1/audio"):
                return (200, ["X-Neptone-Representation-State": s.representationState, "X-Neptone-Duration-MS": "60000"], Data())
            case ("GET", "/v1/echo"), ("POST", "/v1/echo"):
                var echo: [String: String] = ["query": request.url?.query ?? ""]
                for name in ["If-Match", "If-None-Match", "Range", "Content-Type", "Idempotency-Key"] {
                    echo[name] = request.value(forHTTPHeaderField: name)
                }
                if let body = request.httpBody { echo["body"] = String(decoding: body, as: UTF8.self) }
                return (200, ["Content-Type": "application/json", "ETag": "\"abc\"",
                              "X-Neptone-Server-Date": "Sun, 13 Dec 2026 09:00:00 GMT"], try! JSONSerialization.data(withJSONObject: echo))
            case ("GET", "/v1/me"):
                let body = """
                {"account":{"id":"acct1","display_name":"Alice","role":"listener"},"device":{"id":"dev1","uri":"urn:neptone:device:test-phone"},
                 "grants":[{"library_id":"books","media_kinds":["audiobook"]},{"library_id":"mix","media_kinds":["podcast","music"]}],
                 "certificate":{"not_after":1900000000,"renew_after":\(Int(s.renewAfter.timeIntervalSince1970.clamped)),"renewal_available":\(s.renewalAvailable)}}
                """
                return (200, ["Content-Type": "application/json", "Date": "Sun, 13 Dec 2026 09:00:00 GMT",
                              "X-Neptone-Server-Date": "Sun, 13 Dec 2026 09:00:00 GMT"], Data(body.utf8))
            case ("POST", "/v1/me/certificate"):
                guard let body = request.httpBody,
                      let json = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                      let csr = json["csr_pem"], let der = PEM.blocks(csr, type: "CERTIFICATE REQUEST").first else {
                    return problem(400, "invalid_csr")
                }
                // Pull the public key out of the request: SEQUENCE { info { v, subject, spki{alg, BIT STRING} } }.
                guard let info = try? DER.parseAll(der).children().first?.children(), info.count == 4,
                      let spki = try? info[2].children(), spki.count == 2 else { return problem(400, "invalid_csr") }
                let key = Data(spki[1].content.dropFirst())
                s.renewalPosts.append(key)
                if s.acceptedKeys.contains(key) { return problem(409, "key_not_fresh") }
                if s.staleRenewalKeys > 0 {
                    s.staleRenewalKeys -= 1
                    return problem(409, "key_not_fresh")
                }
                // Tightened rule: while a renewal is pending only its own key may replay.
                if let pending = s.pendingKey, pending != key { return problem(409, "renewal_pending") }
                let replay = s.pendingKey == key
                s.pendingKey = key
                if s.loseNextRenewalResponse {
                    s.loseNextRenewalResponse = false
                    return (502, ["X-Neptone-Transport-Error": "connection reset", "X-Neptone-Transport-Error-Kind": "network"], Data())
                }
                let response: [String: Any] = [
                    "device_id": s.renewDeviceID ?? "dev1", "device_uri": "urn:neptone:device:test-phone",
                    "certificate_chain_pem": "CHAIN-\(key.prefix(4).base64EncodedString())", "server_ca_pem": "ROOT",
                    "not_after": Int(s.renewNotAfter.timeIntervalSince1970), "audit_id": "a1",
                ]
                return (replay ? 200 : 201, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: response))
            default:
                return problem(404, "not_found")
            }
        }
    }
}

private extension Double {
    var clamped: Double { Swift.min(Swift.max(self, 0), 4_000_000_000) }
}

/// Software keys only, so tests run identically everywhere; counts creations.
final class CountingKeyFactory: DeviceKeyFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0
    var count: Int { lock.withLock { made } }

    func makeKey() throws -> any DeviceKey {
        lock.withLock { made += 1 }
        return try SystemDeviceKeyFactory(allowSecureEnclave: false).makeKey()
    }

    func load(kind: DeviceKeyKind, representation: Data) throws -> any DeviceKey {
        try SystemDeviceKeyFactory(allowSecureEnclave: false).load(kind: kind, representation: representation)
    }
}

enum TransportFixtures {
    static func credential(key: any DeviceKey, notAfter: Date = Date(timeIntervalSince1970: 1_900_000_000),
                           issuedAt: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> DeviceCredential {
        DeviceCredential(keyKind: key.kind, keyData: key.persistentRepresentation, publicKey: key.publicKeyRaw,
                         chainPEM: "CHAIN", rootPEM: "ROOT", serverName: "localhost", apiAddress: "127.0.0.1:28443",
                         deviceID: "dev1", accountID: "acct1", deviceURI: "urn:neptone:device:test-phone",
                         notAfter: notAfter, issuedAt: issuedAt)
    }
}
