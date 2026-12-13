import Foundation
import Testing
@testable import Neptone

@Suite("Enrollment payload")
struct EnrollmentPayloadTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let fingerprint = String(repeating: "ab", count: 32)

    var payload: EnrollmentPayload {
        EnrollmentPayload(version: 1, serverName: "Home", enrollAddress: "neptone.example.net:8443",
                          apiAddress: "neptone.example.net:9443", serverCASHA256: fingerprint,
                          code: "K7Q2-PL9X", expiresAt: now + 600)
    }

    func json(_ fields: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: fields, options: .sortedKeys), encoding: .utf8)!
    }

    var fields: [String: Any] {
        ["server_name": "Home", "enroll_address": "neptone.example.net:8443", "api_address": "neptone.example.net:9443",
         "server_ca_sha256": fingerprint, "code": "K7Q2-PL9X", "expires_at": 1_800_000_600]
    }

    @Test func urlRoundTrip() throws {
        let url = payload.encodedURL()
        #expect(url.scheme == "neptone")
        #expect(url.host == "enroll")
        #expect(url.absoluteString.hasPrefix("neptone://enroll?v=1&d="))
        #expect(!url.absoluteString.contains("="  + "&") && !url.absoluteString.hasSuffix("="), "unpadded")
        #expect(try EnrollmentPayload.parse(url.absoluteString, now: now) == payload)
    }

    @Test func wireFormatIsStable() {
        let expected = #"{"api_address":"neptone.example.net:9443","code":"K7Q2-PL9X","enroll_address":"neptone.example.net:8443","expires_at":1800000600,"server_ca_sha256":"\#(fingerprint)","server_name":"Home"}"#
        #expect(String(data: payload.jsonData(), encoding: .utf8) == expected)
    }

    @Test func acceptsRawJSONAndBareBase64URL() throws {
        let raw = json(fields)
        #expect(try EnrollmentPayload.parse(raw, now: now) == payload)
        #expect(try EnrollmentPayload.parse(Base64URL.encode(Data(raw.utf8)), now: now) == payload)
        #expect(try EnrollmentPayload.parse("  \n" + payload.encodedURL().absoluteString + "\n", now: now) == payload)
    }

    @Test func ignoresUnknownKeysAndHonoursEmbeddedVersion() throws {
        var extended = fields
        extended["future_hint"] = "x"
        extended["v"] = 1
        #expect(try EnrollmentPayload.parse(json(extended), now: now) == payload)
        extended["v"] = 2
        #expect(throws: EnrollmentPayload.ParseError.unsupportedVersion(2)) { try EnrollmentPayload.parse(json(extended), now: now) }
    }

    @Test func rejectsOtherVersionsInTheURL() {
        let d = Base64URL.encode(payload.jsonData())
        #expect(throws: EnrollmentPayload.ParseError.unsupportedVersion(2)) {
            try EnrollmentPayload.parse("neptone://enroll?v=2&d=\(d)", now: now)
        }
        #expect(throws: EnrollmentPayload.ParseError.missingField("v")) {
            try EnrollmentPayload.parse("neptone://enroll?d=\(d)", now: now)
        }
        #expect(throws: EnrollmentPayload.ParseError.unrecognizedFormat) {
            try EnrollmentPayload.parse("neptone://play?v=1&d=\(d)", now: now)
        }
    }

    @Test(arguments: ["server_name", "enroll_address", "api_address", "server_ca_sha256", "code", "expires_at"])
    func requiresEveryField(_ name: String) {
        var partial = fields
        partial[name] = nil
        #expect(throws: EnrollmentPayload.ParseError.missingField(name)) { try EnrollmentPayload.parse(json(partial), now: now) }
    }

    @Test(arguments: ["https://neptone.example.net:8443", "neptone.example.net", "user@host:443", "host:0", "host:70000",
                      "-bad.example:443", "has space:443", "[zz::1]:443", "a/b:443"])
    func rejectsBadAddresses(_ address: String) {
        var bad = fields
        bad["api_address"] = address
        #expect(throws: EnrollmentPayload.ParseError.invalidAddress(address)) { try EnrollmentPayload.parse(json(bad), now: now) }
    }

    @Test(arguments: ["neptone.example.net:443", "192.168.1.20:8443", "[fd00::1]:443", "localhost:1"])
    func acceptsGoodAddresses(_ address: String) {
        #expect(HostPort.isValid(address))
    }

    @Test func validatesFingerprintAndExpiry() throws {
        var bad = fields
        bad["server_ca_sha256"] = "abc"
        #expect(throws: EnrollmentPayload.ParseError.invalidFingerprint) { try EnrollmentPayload.parse(json(bad), now: now) }
        var upper = fields
        upper["server_ca_sha256"] = fingerprint.uppercased()
        #expect(try EnrollmentPayload.parse(json(upper), now: now).serverCASHA256 == fingerprint)
        #expect(throws: EnrollmentPayload.ParseError.expired) { try EnrollmentPayload.parse(json(fields), now: now + 601) }
    }

    @Test func rejectsGarbage() {
        for text in ["", "hello", "https://example.com", "{not json", Base64URL.encode(Data("plain".utf8))] {
            #expect(throws: EnrollmentPayload.ParseError.self) { try EnrollmentPayload.parse(text, now: now) }
        }
    }

    @Test func shortFingerprintForComparison() {
        #expect(SignInSheet.shortFingerprint(fingerprint) == "AB:AB:AB:AB:AB:AB:AB:AB")
    }
}

@Suite("Sign-in flow")
@MainActor
struct SignInModelTests {
    let account = MockAccountRepository()

    func makeModel() -> SignInModel {
        SignInModel(enrollment: FakeEnrollmentService(delay: .zero), account: account, deviceName: "Test iPhone")
    }

    func code(_ code: String = "K7Q2", expiresIn: TimeInterval = 600) -> String {
        EnrollmentPayload(version: 1, serverName: "Home", enrollAddress: "home.example:8443", apiAddress: "home.example:8443",
                          serverCASHA256: String(repeating: "0f", count: 32), code: code, expiresAt: Date() + expiresIn)
            .encodedURL().absoluteString
    }

    @Test func pasteConfirmAndSignIn() async {
        let model = makeModel()
        model.codeText = code()
        model.submitTypedCode()
        guard case .confirm(let payload) = model.step else {
            Issue.record("expected confirmation, got \(model.step)")
            return
        }
        #expect(payload.serverName == "Home")
        await model.signIn()
        guard case .done(let server) = model.step else {
            Issue.record("expected done")
            return
        }
        #expect(server.grants.count == 3)
        #expect(await account.state() == .signedIn(server))
    }

    @Test func invalidCodeStaysOnEntryWithMessage() {
        let model = makeModel()
        #expect(!model.read("not a code"))
        #expect(model.step == .entry)
        #expect(model.errorMessage == "This isn’t a NeptoneD sign-in code.")
        #expect(!model.read(code(expiresIn: -10)))
        #expect(model.errorMessage?.contains("expired") == true)
    }

    @Test func rejectedEnrollmentReturnsToConfirm() async {
        let model = makeModel()
        model.read(code("bad-code"))
        await model.signIn()
        guard case .confirm = model.step else {
            Issue.record("expected confirmation step")
            return
        }
        #expect(model.errorMessage == "The server didn’t accept this sign-in code.")
        #expect(await account.state() == .signedOut)
        model.startOver()
        #expect(model.step == .entry)
        #expect(model.errorMessage == nil)
    }
}
