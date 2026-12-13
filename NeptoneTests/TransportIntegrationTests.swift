import AVFoundation
import Foundation
import Testing
@testable import Neptone

/// End-to-end tests against a real NeptoneD started by `Transport/run-integration.sh`, which
/// sets `TEST_RUNNER_NEPTONE_TESTBED` to its control endpoint. Skipped otherwise.
private enum Testbed {
    static let control = ProcessInfo.processInfo.environment["NEPTONE_TESTBED"].flatMap(URL.init(string:))
    static var enabled: Bool { control != nil }

    static func call(_ method: String, _ path: String) async throws -> Data {
        var request = URLRequest(url: control!.appending(path: path))
        request.httpMethod = method
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw TestbedError(message: "\(method) \(path): \(status) \(String(decoding: data, as: UTF8.self))") }
        return data
    }

    static func json(_ method: String, _ path: String) async throws -> Any {
        try JSONSerialization.jsonObject(with: try await call(method, path))
    }

    /// A fresh enrollment code from the real server, as the QR text.
    static func enrollment() async throws -> String {
        let object = try #require(try await json("POST", "enrollments") as? [String: Any])
        return try #require(object["qr_payload"] as? String)
    }

    struct TestbedError: Error, CustomStringConvertible { var message: String; var description: String { message } }
}

@Suite("NeptoneD integration", .serialized, .enabled(if: Testbed.enabled))
struct TransportIntegrationTests {
    /// The real key factory: the Secure Enclave where available, else a software key.
    func makeTransport(_ secrets: any SecretStore = InMemorySecretStore()) -> Transport {
        Transport(secrets: secrets)
    }

    func enroll(_ transport: Transport) async throws -> Transport.Enrollment {
        let text = try await Testbed.enrollment()
        let payload = try EnrollmentPayload.parse(text)
        return try await transport.enroll(payload)
    }

    /// The first audiobook track the server lists.
    func firstTrack(_ transport: Transport) async throws -> MediaRef {
        struct Books: Decodable { struct Book: Decodable { var id: String }; var books: [Book] }
        struct Book: Decodable { struct Track: Decodable { var id: String }; var tracks: [Track] }
        var books = Books(books: [])
        for _ in 0..<40 where books.books.isEmpty {
            books = try await transport.json(Books.self, .init("GET", "/v1/books", query: [URLQueryItem(name: "q", value: "Fixture")]))
            if books.books.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
        }
        let id = try #require(books.books.first?.id)
        let book = try await transport.json(Book.self, .init("GET", "/v1/books/\(id)"))
        return MediaRef(.audiobooks, try #require(book.tracks.first?.id))
    }

    @Test func enrollReadPlayRenewAndRevoke() async throws {
        let secrets = InMemorySecretStore()
        let transport = makeTransport(secrets)
        let clock = ContinuousClock()

        // Enroll with the QR text, exactly as pasted.
        let started = clock.now
        let enrollment = try await enroll(transport)
        print("integration: enrolled in \(clock.now - started), key \(enrollment.credential.keyKind), device \(enrollment.credential.deviceURI)")
        #expect(enrollment.credential.serverName == "localhost")
        #expect(enrollment.credential.deviceURI.hasPrefix("urn:neptone:device:"))
        #expect(!enrollment.replayed)

        // GET /v1/me over strict mTLS with the new certificate.
        let me = try await transport.me()
        #expect(me.device.uri == enrollment.credential.deviceURI)
        let certificate = try #require(me.certificate)
        #expect(Date(timeIntervalSince1970: TimeInterval(certificate.not_after)) == enrollment.credential.notAfter)
        #expect(me.appGrants.contains { $0.kind == .audiobooks })

        // Range reads through MediaDataProvider.
        let media = TransportMediaDataProvider(transport: transport)
        let track = try await firstTrack(transport)
        let info = try await media.contentInfo(for: track, profile: .original)
        #expect(info.length > 1_000)
        let head = try await media.read(track, profile: .original, range: 0..<512)
        let tail = try await media.read(track, profile: .original, range: (info.length - 100)..<info.length)
        #expect(head.count == 512 && tail.count == 100)
        await #expect(throws: MediaDataError.outOfRange) { _ = try await media.read(track, profile: .original, range: 0..<(info.length + 1)) }

        // The download fetcher streams the whole file and matches the ranged reads.
        let fetcher = TransportDownloadFetcher(transport: transport, media: media)
        var whole = Data()
        for try await chunk in fetcher.bytes(for: track, profile: .original, from: 0, length: info.length) { whole.append(chunk) }
        #expect(whole.count == info.length)
        #expect(whole.prefix(512) == head)

        // Play through AVPlayer both ways and compare.
        let viaLoader = try await Self.measurePlayback(name: "resource loader") {
            let loader = ResourceLoader(source: ProviderByteSource(provider: media, ref: track, profile: .original))
            return (loader.makeAsset(identifier: track.id), loader)
        }
        let url = try await transport.capabilityURL(path: MediaRoute.path(for: track))
        let viaURL = try await Self.measurePlayback(name: "capability URL") { (AVURLAsset(url: url), nil) }
        print("integration: AVPlayer ready+advancing — resource loader \(viaLoader), capability URL \(viaURL)")

        // A forced renewal: fresh key, new chain, the old key retired after first use.
        let before = try #require(await transport.credential())
        let outcome = try await transport.renewIfDue(force: true)
        guard case .renewed = outcome else {
            Issue.record("expected renewal, got \(outcome)")
            return
        }
        let after = try #require(await transport.credential())
        #expect(after.publicKey != before.publicKey)
        #expect(after.deviceID == before.deviceID)
        #expect(try CredentialStore(secrets: secrets).pending() == nil)
        #expect(try CredentialStore(secrets: secrets).current()?.publicKey == after.publicKey)
        _ = try await transport.me()

        // Revocation by the operator: the next request reports device_denied, once, as an event.
        let events = transport.events()
        try await Self.revoke(deviceID: after.deviceID)
        await transport.stop() // drop pooled connections; a revoked device's live stream also ends
        await #expect(throws: TransportError.deviceDenied) { _ = try await transport.me() }
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .deviceDenied)
        await #expect(throws: MediaDataError.notConnected) { _ = try await TransportMediaDataProvider(transport: transport).contentInfo(for: track, profile: .original) }
    }

    /// A copied device key: the copy starts a renewal (and never uses it); this device's own
    /// renewal is refused with `409 renewal_pending` and surfaces as a key conflict, while its
    /// current key keeps working.
    @Test func renewalByACopyOfTheKeyIsAConflict() async throws {
        let secrets = InMemorySecretStore()
        let device = makeTransport(secrets)
        let enrollment = try await enroll(device)
        let copySecrets = InMemorySecretStore()
        try CredentialStore(secrets: copySecrets).setCurrent(enrollment.credential)
        let copy = makeTransport(copySecrets)
        let stolenKey = try SystemDeviceKeyFactory(allowSecureEnclave: false).makeKey()
        let csr = try CertificateRequest.pem(key: stolenKey, challenge: nil)
        let response = try await copy.send(.init("POST", "/v1/me/certificate", body: try JSONEncoder().encode(["csr_pem": csr])))
        #expect(response.status == 201)

        #expect(try await device.renewIfDue(force: true) == .keyConflict)
        #expect(await device.renewalConflict() != nil)
        _ = try await device.me()
        try await Self.revoke(deviceID: enrollment.credential.deviceID)
    }

    @Test func replayedRedeemReturnsTheSameDevice() async throws {
        // Two transports sharing one Keychain: the second attempt with the same code reuses
        // the saved key, and the server replays (200) instead of refusing.
        let secrets = InMemorySecretStore()
        let text = try await Testbed.enrollment()
        let payload = try EnrollmentPayload.parse(text)
        let first = try await makeTransport(secrets).enroll(payload)
        // Simulate "response lost": put the enrollment key back as if never cleared.
        let key = try SystemDeviceKeyFactory().load(kind: first.credential.keyKind, representation: first.credential.keyData)
        struct Saved: Encodable { var code: String; var expiresAt: Date; var kind: DeviceKeyKind; var data: Data }
        try secrets.set(try JSONEncoder().encode(Saved(code: payload.code, expiresAt: payload.expiresAt, kind: key.kind, data: key.persistentRepresentation)),
                        for: Transport.enrollmentKeyAccount)
        let second = try await makeTransport(secrets).enroll(payload)
        #expect(second.replayed)
        #expect(second.credential.deviceID == first.credential.deviceID)
        #expect(second.credential.chainPEM == first.credential.chainPEM)
        try await Self.revoke(deviceID: first.credential.deviceID)
    }

    @Test func refusesWeakEnrollmentServers() async throws {
        struct Weak: Decodable { var name: String; var addr: String; var qr: String }
        let weak = try JSONDecoder().decode([Weak].self, from: try await Testbed.call("GET", "weak"))
        #expect(weak.count >= 6)
        for server in weak {
            let transport = makeTransport()
            let payload = try EnrollmentPayload.parse(server.qr)
            do {
                _ = try await transport.enroll(payload)
                Issue.record("\(server.name): enrollment succeeded")
            } catch let failure as EngineFailure {
                print("integration: \(server.name) refused: \(failure.kind.rawValue) \(failure.message)")
                #expect([.untrustedServer, .tls].contains(failure.kind), "\(server.name): \(failure)")
                #expect(TransportEnrollmentService.map(failure) == .untrustedServer)
            }
        }
        // No weak server ever received a request: the trust checks ran before any data.
        let hits = try #require(try await Testbed.json("GET", "hits") as? [String: Int])
        #expect(hits.values.allSatisfy { $0 == 0 }, "\(hits)")
    }

    @Test func refusesTamperedPinOnTheRealServer() async throws {
        // The real enrollment listener with a QR whose root hash is wrong.
        let text = try await Testbed.enrollment()
        var payload = try EnrollmentPayload.parse(text)
        payload.serverCASHA256 = Base64URL.encode(Data(repeating: 0xab, count: 32))
        await #expect(throws: EngineFailure.self) { _ = try await makeTransport().enroll(payload) }
        // The code was never sent, so it still works with the right pin.
        let enrollment = try await makeTransport().enroll(try EnrollmentPayload.parse(text))
        try await Self.revoke(deviceID: enrollment.credential.deviceID)
    }

    // MARK: Helpers

    static func revoke(deviceID: String) async throws {
        _ = try await Testbed.call("DELETE", "devices/\(deviceID)")
    }

    /// Loads an asset, plays it until the clock has advanced 0.5 s and returns how long that took.
    @MainActor
    static func measurePlayback(name: String, _ make: () throws -> (AVURLAsset, AnyObject?)) async throws -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        let (asset, keepAlive) = try make()
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        let deadline = start + .seconds(20)
        while clock.now < deadline {
            if item.status == .failed {
                throw Testbed.TestbedError(message: "\(name): \(item.error.map(String.init(describing:)) ?? "failed")")
            }
            if item.currentTime().seconds >= 0.5 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let elapsed = clock.now - start
        player.pause()
        withExtendedLifetime(keepAlive) {}
        #expect(item.currentTime().seconds >= 0.5, "\(name) did not play")
        return elapsed
    }
}
