import CryptoKit
import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Neptone

/// The Go golden vectors (Transport/go/mobile/neptonetls/testdata), made by a generator that
/// mirrors NeptoneD's `enroll.BuildCSR` and checked by NeptoneD's own parser.
private enum Golden {
    static let directory = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Transport/go/mobile/neptonetls/testdata")
    static let seed = Data(0..<32)
    static let code = "abcdefgh234567abcdefgh234567abcdef"

    static func csr(_ name: String) throws -> Data {
        let text = try String(contentsOf: directory.appending(path: name), encoding: .utf8)
        return try #require(PEM.blocks(text, type: "CERTIFICATE REQUEST").first)
    }

    /// certificationRequestInfo (the signed bytes) and the signature of a request.
    static func split(_ der: Data) throws -> (info: Data, algorithm: Data, signature: Data) {
        let parts = try DER.parseAll(der).children()
        #expect(parts.count == 3)
        return (Data(parts[0].raw), Data(parts[1].raw), Data(parts[2].content.dropFirst()))
    }
}

@Suite("Certificate requests")
struct CertificateRequestTests {
    let key = SoftwareDeviceKey(key: try! MLDSA65.PrivateKey(seedRepresentation: Golden.seed, publicKey: nil))

    @Test func enrollmentRequestMatchesGoldenVector() throws {
        let golden = try Golden.split(try Golden.csr("csr-enroll.pem"))
        #expect(Data(CertificateRequest.info(publicKey: key.publicKeyRaw, challenge: Golden.code)) == golden.info)
        let ours = try Golden.split(try CertificateRequest.build(key: key, challenge: Golden.code))
        #expect(ours.info == golden.info)
        #expect(ours.algorithm == golden.algorithm)
        // ML-DSA signing is hedged, so signatures differ; both must verify with an empty context.
        let pub = try MLDSA65.PublicKey(rawRepresentation: key.publicKeyRaw)
        #expect(pub.isValidSignature(ours.signature, for: ours.info))
        #expect(pub.isValidSignature(golden.signature, for: golden.info))
        try writeVectorIfRequested("swift-enroll.pem", challenge: Golden.code)
    }

    @Test func renewalRequestMatchesGoldenVector() throws {
        let golden = try Golden.split(try Golden.csr("csr-renew.pem"))
        let ours = try Golden.split(try CertificateRequest.build(key: key, challenge: nil))
        #expect(ours.info == golden.info)
        #expect(ours.algorithm == golden.algorithm)
        try writeVectorIfRequested("swift-renew.pem", challenge: nil)
    }

    @Test func structureIsExactlyTheServerProfile() throws {
        let der = try CertificateRequest.build(key: key, challenge: Golden.code)
        let info = try DER.parseAll(der).children()[0].children()
        #expect(info.count == 4)
        #expect(Array(info[0].raw) == [0x02, 0x01, 0x00]) // version 0
        #expect(Array(info[1].raw) == [0x30, 0x00]) // empty subject
        let spki = try info[2].children()
        #expect(Array(spki[0].raw) == DER.sequence(DER.oid(CertificateRequest.mlDSA65OID))) // no parameters
        #expect(spki[1].content.count == 1 + 1_952)
        #expect(info[3].tag == 0xa0)
        let attributes = try info[3].children()
        #expect(attributes.count == 1)
        let attribute = try attributes[0].children()
        #expect(Array(attribute[0].raw) == DER.oid(CertificateRequest.challengePasswordOID))
        let values = try attribute[1].children()
        #expect(values.count == 1 && values[0].tag == 0x0c && String(decoding: values[0].content, as: UTF8.self) == Golden.code)
    }

    /// `TEST_RUNNER_NEPTONE_WRITE_CSR_VECTORS=1` writes Swift-built requests for the Go test
    /// `TestSwiftBuiltCSRs`, which runs NeptoneD's parser checks over them.
    private func writeVectorIfRequested(_ name: String, challenge: String?) throws {
        guard ProcessInfo.processInfo.environment["NEPTONE_WRITE_CSR_VECTORS"] != nil else { return }
        try CertificateRequest.pem(key: key, challenge: challenge)
            .write(to: Golden.directory.appending(path: name), atomically: true, encoding: .utf8)
    }
}

@Suite("Transport errors")
struct TransportErrorTests {
    @Test func mapsEngineHeaders() {
        #expect(TransportError.from(status: 502, headers: ["X-Neptone-Transport-Error": "pin mismatch", "X-Neptone-Transport-Error-Kind": "tls"], body: Data())
            == .upstream(kind: "tls", message: "pin mismatch"))
        #expect(TransportError.from(status: 502, headers: ["X-Neptone-Transport-Error": "remote error: tls: expired certificate",
                                                          "X-Neptone-Transport-Error-Kind": "credential_expired"], body: Data())
            == .credentialExpired)
        #expect(TransportError.from(status: 502, headers: ["x-neptone-transport-error": "dial"], body: Data())
            == .upstream(kind: "network", message: "dial"))
        #expect(TransportError.from(status: 403, headers: ["X-Neptone-Transport-Error": "token", "X-Neptone-Transport-Error-Kind": "loopback"], body: Data())
            == .loopback("token"))
    }

    @Test func mapsServerProblems() {
        let body = { (code: String) in Data("{\"code\":\"\(code)\",\"request_id\":\"req-9\"}".utf8) }
        #expect(TransportError.from(status: 403, headers: [:], body: body("device_expired")) == .credentialExpired)
        #expect(TransportError.from(status: 403, headers: [:], body: body("device_denied")) == .deviceDenied)
        #expect(TransportError.from(status: 403, headers: [:], body: body("account_disabled")) == .accountDisabled)
        #expect(TransportError.from(status: 409, headers: [:], body: body("media_revision_changed"))
            == .server(status: 409, problem: ServerProblem(code: "media_revision_changed", requestID: "req-9")))
        #expect(TransportError.from(status: 500, headers: [:], body: Data("oops".utf8)) == .server(status: 500, problem: nil))
        #expect(TransportError.from(status: 206, headers: [:], body: Data()) == nil)
    }

    @Test func tlsFailuresAreNotTransient() {
        #expect(!TransportError.upstream(kind: "tls", message: "").isTransient)
        #expect(TransportError.upstream(kind: "network", message: "").isTransient)
        #expect(TransportError.server(status: 503, problem: nil).isTransient)
        #expect(!TransportError.deviceDenied.isTransient)
    }

    @Test func enrollmentFailuresMapToUserErrors() {
        #expect(TransportEnrollmentService.map(EngineFailure(kind: .untrustedServer, message: "root hash")) == .untrustedServer)
        #expect(TransportEnrollmentService.map(EngineFailure(kind: .tls, message: "handshake")) == .untrustedServer)
        #expect(TransportEnrollmentService.map(EngineFailure(kind: .verify, message: "chain")) == .untrustedServer)
        #expect(TransportEnrollmentService.map(EngineFailure(kind: .network, message: "refused")) == .unreachable)
        guard case .rejected = TransportEnrollmentService.map(EngineFailure(kind: .http, message: "", status: 403, code: "enrollment_refused")) else {
            Issue.record("403 must be a rejection")
            return
        }
    }
}

@Suite("Transport lifecycle and renewal", .timeLimit(.minutes(1)))
struct TransportRenewalTests {
    let secrets = InMemorySecretStore()
    let server = FakeTransportServer()
    let keys = CountingKeyFactory()
    let clock = Clock()

    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    func makeTransport() -> Transport {
        let clock = clock
        return Transport(secrets: secrets, engine: server, keys: keys, http: server, retryDelay: .zero, now: { clock.now })
    }

    /// Enrolls through the fake server and returns the transport.
    func enrolled() async throws -> Transport {
        let transport = makeTransport()
        let payload = EnrollmentPayload(version: 1, serverName: "localhost", enrollAddress: "127.0.0.1:28441",
                                        apiAddress: "127.0.0.1:28443", serverCASHA256: Base64URL.encode(Data(count: 32)),
                                        code: Golden.code, expiresAt: clock.now + 600)
        _ = try await transport.enroll(payload)
        return transport
    }

    @Test func enrollStoresCredentialAndStarts() async throws {
        let transport = try await enrolled()
        let credential = try #require(try CredentialStore(secrets: secrets).current())
        #expect(credential.deviceURI == "urn:neptone:device:test-phone")
        #expect(credential.rootPEM == "ROOT")
        #expect(credential.apiAddress == "127.0.0.1:28443")
        #expect(try secrets.data(for: Transport.enrollmentKeyAccount) == nil)
        let me = try await transport.me()
        #expect(Set(me.appGrants.map(\.kind)) == [.audiobooks, .podcasts, .music])
        let request = try #require(server.with { $0.enrollRequests.first })
        let csr = try #require(PEM.blocks(request.csr_pem, type: "CERTIFICATE REQUEST").first)
        let info = try DER.parseAll(csr).children()[0]
        #expect(info.raw.count > 1_960) // carries the challenge attribute
    }

    @Test func lostEnrollmentResponseRetriesWithSameKeyAndCode() async throws {
        server.with { $0.enrollFailures = [EngineFailure(kind: .network, message: "connection lost after the handshake")] }
        _ = try await enrolled()
        let requests = server.with { $0.enrollRequests }
        #expect(requests.count == 2)
        #expect(requests[0].public_key == requests[1].public_key)
        #expect(requests[0].code == requests[1].code)
        #expect(keys.count == 1)
    }

    @Test func pendingEnrollmentKeyIsReusedAcrossAttempts() async throws {
        server.with { $0.enrollFailures = Array(repeating: EngineFailure(kind: .network, message: "down"), count: 2) }
        await #expect(throws: EngineFailure.self) { _ = try await enrolled() }
        #expect(try secrets.data(for: Transport.enrollmentKeyAccount) != nil)
        _ = try await enrolled() // a later attempt with the same code (e.g. the app relaunched)
        let keysSent = Set(server.with { $0.enrollRequests.map(\.public_key) })
        #expect(keysSent.count == 1)
    }

    @Test func untrustedServerIsNeverRetried() async throws {
        server.with { $0.enrollFailures = [EngineFailure(kind: .untrustedServer, message: "root hash")] }
        await #expect(throws: EngineFailure.self) { _ = try await enrolled() }
        #expect(server.with { $0.enrollRequests.count } == 1)
        #expect(try CredentialStore(secrets: secrets).current() == nil)
    }

    @Test func notDueBeforeHalfLife() async throws {
        let transport = try await enrolled()
        #expect(try await transport.renewIfDue() == .notDue(renewAfter: try #require(await transport.credential()).renewAfter))
        #expect(server.with { $0.requests.contains("POST /v1/me/certificate") } == false)
    }

    @Test func renewalSwapsKeysAfterFirstUse() async throws {
        let transport = try await enrolled()
        let old = try #require(await transport.credential())
        clock.now = old.renewAfter + 60
        server.with { $0.renewAfter = old.renewAfter }
        let events = transport.events()
        let outcome = try await transport.renewIfDue()
        #expect(outcome == .renewed(notAfter: Date(timeIntervalSince1970: 2_000_000_000)))
        let store = CredentialStore(secrets: secrets)
        let current = try #require(try store.current())
        #expect(current.publicKey != old.publicKey)
        #expect(try store.pending() == nil)
        // The engine was restarted on the same port and token with the new key.
        let starts = server.with { $0.starts }
        #expect(starts.last?.key == current.publicKey)
        // The first start picks a port; every restart asks for that same port.
        #expect(starts.count >= 2)
        #expect(starts.dropFirst().allSatisfy { $0.config.port == 40_001 })
        #expect(Set(starts.map(\.config.token)).count == 1)
        // The old key no longer authenticates.
        #expect(server.with { $0.acceptedKeys } == [current.publicKey])
        var iterator = events.makeAsyncIterator()
        #expect(await nextAccountEvent(&iterator) == .renewed(notAfter: current.notAfter))
        // The renewal CSR has no attributes and a fresh key.
        #expect(keys.count == 2)
    }

    /// NeptoneD activates a renewed key on its first use and refuses the loser of two
    /// concurrent first uses with `device_denied`. Requests made while the renewal is being
    /// confirmed wait for it, so the app never reads that refusal as a revocation.
    @Test func requestsDuringActivationWaitAndAreNotReadAsRevocation() async throws {
        let transport = try await enrolled()
        server.with { $0.stallFirstPendingUse = true }
        let events = transport.events()
        let renewal = Task { try await transport.renewIfDue(force: true) }
        while !server.with({ $0.stalled }) { await Task.yield() }
        let concurrent = Task { try await transport.send(Transport.Request("GET", "/v1/echo")) }
        for _ in 0..<50 { await Task.yield() }
        #expect(server.with { $0.requests.contains("GET /v1/echo") } == false)
        server.releaseStall()
        guard case .renewed = try await renewal.value else { Issue.record("expected renewal"); return }
        #expect(try await concurrent.value.status == 200)
        let current = try #require(try CredentialStore(secrets: secrets).current())
        #expect(server.with { $0.acceptedKeys } == [current.publicKey])
        var iterator = events.makeAsyncIterator()
        #expect(await nextAccountEvent(&iterator) == .renewed(notAfter: current.notAfter))
    }

    @Test func lostRenewalResponseReplaysTheSameKey() async throws {
        let transport = try await enrolled()
        server.with { $0.loseNextRenewalResponse = true }
        let outcome = try await transport.renewIfDue(force: true)
        guard case .renewed = outcome else { Issue.record("expected renewal, got \(outcome)"); return }
        let posts = server.with { $0.renewalPosts }
        #expect(posts.count == 2 && posts[0] == posts[1])
        #expect(try CredentialStore(secrets: secrets).current()?.publicKey == posts[0])
        #expect(try CredentialStore(secrets: secrets).renewalKey() == nil)
    }

    /// The key is saved before its CSR is sent: after a crash (or a response lost twice), the
    /// next attempt replays it rather than tripping `409 renewal_pending` with a new key.
    @Test func interruptedRenewalResumesWithSavedKey() async throws {
        let transport = try await enrolled()
        server.with { $0.upstreamFailure = ("network", "connection reset") }
        await #expect(throws: TransportError.self) { _ = try await transport.renewIfDue(force: true) }
        let saved = try #require(try CredentialStore(secrets: secrets).renewalKey())
        server.with { $0.upstreamFailure = nil; $0.pendingKey = saved.publicKey } // the server had applied it
        await transport.stop()

        let relaunched = makeTransport()
        let outcome = try await relaunched.renewIfDue() // not due by the clock, but interrupted
        guard case .renewed = outcome else { Issue.record("expected renewal, got \(outcome)"); return }
        #expect(Set(server.with { $0.renewalPosts }) == [saved.publicKey])
        #expect(try CredentialStore(secrets: secrets).current()?.publicKey == saved.publicKey)
    }

    /// `409 key_not_fresh` (the key is in the server's key history): a fresh key, saved before
    /// it is sent, and one more try.
    @Test func keyNotFreshRetriesOnceWithAFreshKey() async throws {
        let transport = try await enrolled()
        server.with { $0.staleRenewalKeys = 1 }
        let outcome = try await transport.renewIfDue(force: true)
        guard case .renewed = outcome else { Issue.record("expected renewal, got \(outcome)"); return }
        let posts = server.with { $0.renewalPosts }
        #expect(posts.count == 2 && posts[0] != posts[1])
        #expect(try CredentialStore(secrets: secrets).current()?.publicKey == posts[1])
        #expect(try CredentialStore(secrets: secrets).renewalKey() == nil)
    }

    @Test func keyNotFreshTwiceGivesUp() async throws {
        let transport = try await enrolled()
        let before = try #require(await transport.credential())
        server.with { $0.staleRenewalKeys = 2 }
        await #expect(throws: TransportError.self) { _ = try await transport.renewIfDue(force: true) }
        #expect(server.with { $0.renewalPosts.count } == 2, "one retry, not a loop")
        #expect(try CredentialStore(secrets: secrets).renewalKey() == nil)
        #expect(await transport.credential()?.publicKey == before.publicKey, "the current key still works")
    }

    /// A copy of the device key renewed first: the server refuses ours with
    /// `409 renewal_pending`. The app keeps working on its current key, records the conflict
    /// for the account screen and stops retrying on its own.
    @Test func renewalPendingForAnotherKeyIsAConflict() async throws {
        let transport = try await enrolled()
        let events = transport.events()
        server.with { $0.pendingKey = Data(repeating: 7, count: 1_952) }
        #expect(try await transport.renewIfDue(force: true) == .keyConflict)
        #expect(try CredentialStore(secrets: secrets).pending() == nil)
        #expect(try CredentialStore(secrets: secrets).renewalKey() == nil)
        #expect(await transport.renewalConflict() != nil)
        var iterator = events.makeAsyncIterator()
        #expect(await nextAccountEvent(&iterator) == .renewalConflict)
        _ = try await transport.me() // the current key still works
        let posts = server.with { $0.renewalPosts.count }
        let old = try #require(await transport.credential())
        clock.now = old.renewAfter + 60
        #expect(try await transport.renewIfDue() == .keyConflict)
        #expect(server.with { $0.renewalPosts.count } == posts)
        // Re-enrolling clears it.
        await transport.eraseCredentials()
        #expect(await transport.renewalConflict() == nil)
    }

    @Test func expiredHandshakeAlertMeansReEnroll() async throws {
        let transport = try await enrolled()
        let events = transport.events()
        server.with { $0.upstreamFailure = ("credential_expired", "remote error: tls: expired certificate") }
        await #expect(throws: TransportError.credentialExpired) { _ = try await transport.me() }
        var iterator = events.makeAsyncIterator()
        #expect(await nextAccountEvent(&iterator) == .credentialExpired)
    }

    @Test func locallyExpiredCredentialIsNotSent() async throws {
        let transport = try await enrolled()
        let before = server.with { $0.requests.count }
        clock.now = Date(timeIntervalSince1970: 1_900_000_000)
        await #expect(throws: TransportError.credentialExpired) { _ = try await transport.me() }
        #expect(server.with { $0.requests.count } == before)
    }

    @Test func renewalRespectsServerAvailability() async throws {
        let transport = try await enrolled()
        let old = try #require(await transport.credential())
        clock.now = old.renewAfter + 60
        server.with { $0.renewAfter = old.renewAfter; $0.renewalAvailable = false }
        #expect(try await transport.renewIfDue() == .unavailable)
    }

    @Test func failedVerificationKeepsTheOldCredential() async throws {
        let transport = try await enrolled()
        let old = try #require(await transport.credential())
        server.with { $0.verifyFailure = EngineFailure(kind: .verify, message: "leaf key mismatch") }
        await #expect(throws: TransportError.self) { _ = try await transport.renewIfDue(force: true) }
        let store = CredentialStore(secrets: secrets)
        #expect(try store.current()?.publicKey == old.publicKey)
        #expect(try store.pending() == nil)
        _ = try await transport.me()
    }

    @Test func renewalThatChangesDeviceIdentityIsRefused() async throws {
        let transport = try await enrolled()
        server.with { $0.renewDeviceID = "someone-else" }
        await #expect(throws: TransportError.invalidResponse("renewal changed the device identity")) {
            _ = try await transport.renewIfDue(force: true)
        }
        #expect(try CredentialStore(secrets: secrets).pending() == nil)
    }

    /// Crash after phase 1 (pending written) but before the first use: the next launch uses
    /// the pending key, which the server then activates.
    @Test func crashAfterPendingWriteRecoversOnLaunch() async throws {
        let first = try await enrolled()
        let old = try #require(await first.credential())
        // Simulate phase 1 by hand: the server issued a new chain for a fresh key.
        let key = try keys.makeKey()
        var renewed = TransportFixtures.credential(key: key, notAfter: Date(timeIntervalSince1970: 2_000_000_000))
        renewed.chainPEM = "NEW"
        server.with { $0.pendingKey = key.publicKeyRaw }
        try CredentialStore(secrets: secrets).setPending(renewed)
        await first.stop()

        let relaunched = makeTransport()
        _ = try await relaunched.start()
        let store = CredentialStore(secrets: secrets)
        #expect(try store.current()?.publicKey == key.publicKeyRaw)
        #expect(try store.pending() == nil)
        #expect(server.with { $0.acceptedKeys } == [key.publicKeyRaw])
        #expect(old.publicKey != key.publicKeyRaw)
    }

    /// Crash with a pending credential the server never activated and no longer accepts
    /// (e.g. replaced by another renewal): fall back to the current key.
    @Test func refusedPendingFallsBackToCurrent() async throws {
        let first = try await enrolled()
        let old = try #require(await first.credential())
        let stale = TransportFixtures.credential(key: try keys.makeKey())
        try CredentialStore(secrets: secrets).setPending(stale)
        await first.stop()

        let relaunched = makeTransport()
        _ = try await relaunched.start()
        let store = CredentialStore(secrets: secrets)
        #expect(try store.current()?.publicKey == old.publicKey)
        #expect(try store.pending() == nil)
        _ = try await relaunched.me()
    }

    /// Crash between promote's writes (current already equals pending).
    @Test func crashDuringPromoteIsHarmless() async throws {
        let first = try await enrolled()
        let current = try #require(try CredentialStore(secrets: secrets).current())
        try CredentialStore(secrets: secrets).setPending(current)
        await first.stop()
        let relaunched = makeTransport()
        _ = try await relaunched.start()
        #expect(try CredentialStore(secrets: secrets).pending() == nil)
        _ = try await relaunched.me()
    }

    @Test func meReportsServerContactWithServerTime() async throws {
        let transport = try await enrolled()
        let events = transport.events()
        _ = try await transport.me()
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .serverContact(serverTime: Date(timeIntervalSince1970: 1_797_152_400)))
        let response = try await transport.send(.init("GET", "/v1/me"))
        #expect(response.serverTime == Date(timeIntervalSince1970: 1_797_152_400))
    }

    // MARK: AuthenticatedHTTP

    func exchange(_ transport: Transport, _ method: HTTPRequest.Method = .get, _ path: String,
                  headers: HTTPFields = [:], body: HTTPBody? = nil) async throws -> (AuthenticatedHTTPResponse, Data) {
        let request = HTTPRequest(method: method, scheme: nil, authority: nil, path: path, headerFields: headers)
        let result = try await transport.send(request, body: body)
        var data = Data()
        if let body = result.body { data = try await Data(collecting: body, upTo: 1 << 20) }
        return (result, data)
    }

    @Test func authenticatedHTTPReturnsEveryResponseWithServerDate() async throws {
        let transport = try await enrolled()
        var headers = HTTPFields()
        headers[HTTPField.Name("If-Match")!] = "\"9f86d081\""
        headers[HTTPField.Name("If-None-Match")!] = "*"
        headers[HTTPField.Name("Idempotency-Key")!] = "7c0e2f3a-0b1c-4d5e-8f90-123456789abc"
        let (ok, data) = try await exchange(transport, .post, "/v1/echo?limit=200&cursor=a%2Bb", headers: headers, body: HTTPBody("{\"x\":1}"))
        #expect(ok.response.status.code == 200)
        #expect(ok.serverDate == Date(timeIntervalSince1970: 1_797_152_400))
        #expect(ok.response.headerFields[.eTag] == "\"abc\"")
        let echo = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(echo["If-Match"] == "\"9f86d081\"") // byte-exact, quotes intact
        #expect(echo["If-None-Match"] == "*")
        #expect(echo["query"] == "limit=200&cursor=a%2Bb")
        #expect(echo["body"] == "{\"x\":1}")

        // A server error is a response, not a thrown error.
        let (notFound, problem) = try await exchange(transport, .get, "/v1/nothing-here")
        #expect(notFound.response.status.code == 404)
        #expect(String(decoding: problem, as: UTF8.self).contains("not_found"))
        server.with { $0.denied = true }
        let (denied, _) = try await exchange(transport, .get, "/v1/me")
        #expect(denied.response.status.code == 403)
    }

    @Test func authenticatedHTTPThrowsOnlyWithoutAServerResponse() async throws {
        await #expect(throws: AuthenticatedHTTPError.notEnrolled) { _ = try await exchange(makeTransport(), .get, "/v1/me") }
        let transport = try await enrolled()
        server.with { $0.upstreamFailure = ("tls", "remote error: tls: bad certificate") }
        await #expect(throws: AuthenticatedHTTPError.handshakeRefused("remote error: tls: bad certificate")) { _ = try await exchange(transport, .get, "/v1/me") }
        server.with { $0.upstreamFailure = ("network", "dial tcp: connection refused") }
        await #expect(throws: AuthenticatedHTTPError.network("dial tcp: connection refused")) { _ = try await exchange(transport, .get, "/v1/me") }
        server.with { $0.upstreamFailure = ("credential_expired", "remote error: tls: expired certificate") }
        await #expect(throws: AuthenticatedHTTPError.certificateExpired) { _ = try await exchange(transport, .get, "/v1/me") }
        server.with { $0.upstreamFailure = nil }
        clock.now = Date(timeIntervalSince1970: 1_900_000_000)
        await #expect(throws: AuthenticatedHTTPError.certificateExpired) { _ = try await exchange(transport, .get, "/v1/me") }
    }

    @Test func authenticatedHTTPRestartsAVanishedProxyOnce() async throws {
        let transport = try await enrolled()
        let starts = server.with { $0.starts.count }
        server.with { $0.loopbackFailures = 1 }
        let (ok, _) = try await exchange(transport, .get, "/v1/me")
        #expect(ok.response.status.code == 200)
        #expect(server.with { $0.starts.count } == starts + 1)
    }

    @Test func streamsChooseSeekableOrLive() async throws {
        let transport = try await enrolled()
        let track = MediaRef(.audiobooks, "t1")
        let original = try await transport.open(track, profile: .original, at: 12)
        #expect(!original.isLive && original.startTime == 0 && original.url.query == nil)
        #expect(original.url.path.hasSuffix("/v1/tracks/t1/audio") && original.url.path.hasPrefix("/_t/"))

        let live = try await transport.open(track, profile: AudioProfile("64"), at: 12.3456)
        #expect(live.isLive && live.startTime == 12.346)
        #expect(live.url.query == "profile=64&t=12.346")
        let fromStart = try await transport.open(track, profile: AudioProfile("64"), at: 0)
        #expect(fromStart.url.query == "profile=64")
        let pastEnd = try await transport.open(track, profile: AudioProfile("64"), at: 75)
        #expect(pastEnd.startTime == 59) // t must stay below the duration

        server.with { $0.representationState = "cached" }
        let cached = try await transport.open(track, profile: AudioProfile("64"), at: 12)
        #expect(!cached.isLive && cached.url.query == "profile=64")
    }

    @Test func parsesHTTPDates() {
        #expect(Transport.parseHTTPDate("Sun, 13 Dec 2026 09:00:00 GMT") == Date(timeIntervalSince1970: 1_797_152_400))
        #expect(Transport.parseHTTPDate("Thu, 01 Jan 1970 00:00:00 GMT") == Date(timeIntervalSince1970: 0))
        #expect(Transport.parseHTTPDate("yesterday") == nil)
    }

    @Test func revocationIsReportedOnce() async throws {
        let transport = try await enrolled()
        let events = transport.events()
        server.with { $0.denied = true }
        await #expect(throws: TransportError.deviceDenied) { _ = try await transport.me() }
        var iterator = events.makeAsyncIterator()
        #expect(await nextAccountEvent(&iterator) == .deviceDenied)
    }

    @Test func expiredCredentialIsNotStarted() async throws {
        let transport = try await enrolled()
        await transport.stop()
        clock.now = Date(timeIntervalSince1970: 1_900_000_001)
        await #expect(throws: TransportError.credentialExpired) { _ = try await transport.start() }
    }

    @Test func serverSaysExpired() async throws {
        let transport = try await enrolled()
        let events = transport.events()
        server.with { $0.expired = true }
        await #expect(throws: TransportError.credentialExpired) { _ = try await transport.me() }
        var iterator = events.makeAsyncIterator()
        #expect(await nextAccountEvent(&iterator) == .credentialExpired)
    }

    @Test func loopbackFailureRestartsTheProxyOnce() async throws {
        let transport = try await enrolled()
        let startsBefore = server.with { $0.starts.count }
        server.with { $0.loopbackFailures = 1 }
        _ = try await transport.me()
        #expect(server.with { $0.starts.count } == startsBefore + 1)
        server.with { $0.loopbackFailures = 2 }
        await #expect(throws: TransportError.self) { _ = try await transport.me() }
    }

    @Test func upstreamFailuresAreTypedAndNotRetried() async throws {
        let transport = try await enrolled()
        server.with { $0.upstreamFailure = ("tls", "tls: server certificate is not pinned") }
        let before = server.with { $0.requests.count }
        await #expect(throws: TransportError.upstream(kind: "tls", message: "tls: server certificate is not pinned")) {
            _ = try await transport.me()
        }
        #expect(server.with { $0.requests.count } == before + 1)
    }

    @Test func capabilityURLsCarryTheLaunchToken() async throws {
        let transport = try await enrolled()
        let url = try await transport.capabilityURL(path: "/v1/tracks/t1/audio")
        let endpoint = try #require(server.with { $0.active?.endpoint })
        #expect(url.absoluteString == "http://127.0.0.1:\(endpoint.port)/_t/\(endpoint.token)/v1/tracks/t1/audio")
        #expect(endpoint.token.count == 64)
    }

    @Test func eraseRemovesEverything() async throws {
        let transport = try await enrolled()
        try CredentialStore(secrets: secrets).setPending(TransportFixtures.credential(key: try keys.makeKey()))
        await transport.eraseCredentials()
        #expect(try CredentialStore(secrets: secrets).current() == nil)
        #expect(try CredentialStore(secrets: secrets).pending() == nil)
        #expect(await transport.isEnrolled == false)
        await #expect(throws: TransportError.notEnrolled) { _ = try await transport.me() }
    }
}

@Suite("Media routes")
struct MediaRouteTests {
    @Test func routesPerKind() {
        #expect(MediaRoute.path(for: MediaRef(.audiobooks, "t1")) == "/v1/tracks/t1/audio")
        #expect(MediaRoute.path(for: MediaRef(.podcasts, "e/1")) == "/v1/episodes/e%2F1/audio")
        #expect(MediaRoute.path(for: MediaRef(.music, "m1")) == "/v1/music/tracks/m1/audio")
    }

    @Test func contentTypes() {
        #expect(MediaRoute.contentType("audio/mp4") == "public.mpeg-4-audio")
        #expect(MediaRoute.contentType("audio/mpeg; charset=binary") == "public.mp3")
        #expect(MediaRoute.contentType(nil) == "public.audio")
    }
}

/// The next event other than routine server contact.
func nextAccountEvent(_ iterator: inout AsyncStream<Transport.Event>.Iterator) async -> Transport.Event? {
    while let event = await iterator.next() {
        if case .serverContact = event { continue }
        return event
    }
    return nil
}
