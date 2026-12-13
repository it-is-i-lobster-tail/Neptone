import Foundation
import Testing
@testable import Neptone

@Suite("Enrollment payload")
struct EnrollmentPayloadTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    /// base64url SHA-256 (43 characters).
    let fingerprint = "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJq80"
    let code = "abcdefgh234567abcdefgh234567abcdef"

    var payload: EnrollmentPayload {
        EnrollmentPayload(version: 1, serverName: "neptone.example.net", enrollAddress: "neptone.example.net:8444",
                          apiAddress: "neptone.example.net:8443", serverCASHA256: fingerprint,
                          code: code, expiresAt: now + 600)
    }

    var text: String {
        "neptone://enroll?v=1&n=neptone.example.net&e=neptone.example.net:8444&a=neptone.example.net:8443&ca=\(fingerprint)&c=\(code)&x=1800000600"
    }

    /// The payload with one `key=value` replaced (or removed with nil).
    func with(_ key: String, _ value: String?) -> String {
        var parts = text.replacingOccurrences(of: "neptone://enroll?", with: "").split(separator: "&").map(String.init)
        let index = parts.firstIndex { $0.hasPrefix(key + "=") }!
        if let value { parts[index] = "\(key)=\(value)" } else { parts.remove(at: index) }
        return "neptone://enroll?" + parts.joined(separator: "&")
    }

    @Test func parsesTheServerFormat() throws {
        #expect(try EnrollmentPayload.parse(text, now: now) == payload)
        #expect(payload.encodedString() == text)
    }

    @Test func acceptsPastedTextWithWhitespace() throws {
        #expect(try EnrollmentPayload.parse("  \n" + text + "\n\t", now: now) == payload)
    }

    /// NeptoneD's own encoder output (internal/enroll QR.String) for an IPv6 enroll address.
    @Test func decodesPercentEncodedIPv6() throws {
        let v6 = text.replacingOccurrences(of: "e=neptone.example.net:8444", with: "e=%5Bfd00::1%5D:8444")
        let parsed = try EnrollmentPayload.parse(v6, now: now)
        #expect(parsed.enrollAddress == "[fd00::1]:8444")
        #expect(parsed.encodedString() == v6)
    }

    @Test(arguments: [
        "v=1&n=a.example&e=a.example:1&a=a.example:2&c=CODE&ca=FP&x=1800000600", // order
        "v=1&n=a.example&e=a.example:1&a=a.example:2&ca=FP&c=CODE&x=1800000600&extra=1", // unknown key
        "v=1&n=a.example&n=a.example&e=a.example:1&a=a.example:2&ca=FP&c=CODE&x=1800000600", // duplicate
        "v=1&n=a.example&e=a.example:1&a=a.example:2&ca=FP&c=CODE", // missing
        "n=a.example&e=a.example:1&a=a.example:2&ca=FP&c=CODE&x=1800000600", // missing v
        "v=1&n=a.example&e=a.example:1&a=a.example:2&ca=FP&c&x=1800000600", // key without value
    ])
    func rejectsWrongKeys(_ query: String) {
        let text = "neptone://enroll?" + query.replacingOccurrences(of: "FP", with: fingerprint).replacingOccurrences(of: "CODE", with: code)
        #expect(throws: EnrollmentPayload.ParseError.malformedKeys) { try EnrollmentPayload.parse(text, now: now) }
    }

    @Test func rejectsOtherVersions() {
        #expect(throws: EnrollmentPayload.ParseError.unsupportedVersion("2")) { try EnrollmentPayload.parse(with("v", "2"), now: now) }
        #expect(throws: EnrollmentPayload.ParseError.unsupportedVersion("01")) { try EnrollmentPayload.parse(with("v", "01"), now: now) }
    }

    @Test(arguments: ["https://enroll?v=1", "neptone://play?v=1", "neptone://enroll", "neptone://user@enroll?v=1",
                      "neptone://enroll:1?v=1", "NEPTONE://enroll?v=1"])
    func rejectsOtherSchemesAndHosts(_ prefix: String) {
        let text = prefix + "&" + self.text.replacingOccurrences(of: "neptone://enroll?v=1&", with: "")
        #expect(throws: EnrollmentPayload.ParseError.self) { try EnrollmentPayload.parse(text, now: now) }
    }

    @Test func rejectsFragmentAndPath() {
        #expect(throws: EnrollmentPayload.ParseError.unrecognizedFormat) { try EnrollmentPayload.parse(text + "#x", now: now) }
        #expect(throws: EnrollmentPayload.ParseError.unrecognizedFormat) {
            try EnrollmentPayload.parse(text.replacingOccurrences(of: "enroll?", with: "enroll/x?"), now: now)
        }
    }

    @Test(arguments: [
        "AAAA", // too short
        "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJq80=", // padded
        "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJq8+", // standard alphabet
        "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJq8", // 42 chars (31 bytes)
        "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJq83A", // 44 chars (33 bytes)
        "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJq81", // non-canonical trailing bits
    ])
    func rejectsBadFingerprints(_ value: String) {
        #expect(throws: EnrollmentPayload.ParseError.invalidFingerprint) { try EnrollmentPayload.parse(with("ca", value), now: now) }
    }

    @Test(arguments: ["abcdefgh234567abcdefgh234567abcde", "abcdefgh234567abcdefgh234567abcdefg",
                      "ABCDEFGH234567ABCDEFGH234567ABCDEF", "abcdefgh234567abcdefgh234567abcde1", "abcdefgh234567abcdefgh234567abcde8"])
    func rejectsBadCodes(_ value: String) {
        #expect(throws: EnrollmentPayload.ParseError.invalidCode) { try EnrollmentPayload.parse(with("c", value), now: now) }
    }

    @Test(arguments: ["0", "-5", "+1800000600", "01800000600", "1.5", "soon"])
    func rejectsBadExpiry(_ value: String) {
        #expect(throws: EnrollmentPayload.ParseError.invalidExpiry) { try EnrollmentPayload.parse(with("x", value), now: now) }
    }

    @Test func rejectsExpiredCodes() {
        #expect(throws: EnrollmentPayload.ParseError.expired) { try EnrollmentPayload.parse(text, now: now + 600) }
    }

    @Test(arguments: ["-bad.example", "bad-.example", "has_underscore.example", "a..b", ""])
    func rejectsBadServerNames(_ value: String) {
        #expect(throws: EnrollmentPayload.ParseError.invalidServerName) { try EnrollmentPayload.parse(with("n", value), now: now) }
    }

    @Test(arguments: ["neptone.example.net", "neptone.example.net:0", "neptone.example.net:70000", "neptone.example.net:0443",
                      "user%40host:443", "fd00::1:443", "%5Bfd00::1:443", "has%20space:443", "a/b:443"])
    func rejectsBadAddresses(_ address: String) {
        #expect(throws: EnrollmentPayload.ParseError.self) { try EnrollmentPayload.parse(with("a", address), now: now) }
    }

    @Test(arguments: ["neptone.example.net:443", "192.168.1.20:8443", "[fd00::1]:443", "localhost:1", "127.0.0.1:28441"])
    func acceptsGoodAddresses(_ address: String) {
        #expect(HostPort.isValid(address))
    }

    @Test func rejectsGarbage() {
        for text in ["", "hello", "https://example.com", "{\"code\":1}", "neptone://enroll?v=1&d=e30"] {
            #expect(throws: EnrollmentPayload.ParseError.self) { try EnrollmentPayload.parse(text, now: now) }
        }
    }

    @Test func shortFingerprintForComparison() {
        #expect(SignInSheet.shortFingerprint(fingerprint) == "q83v EjRW eJq8 3vEj")
    }
}

@Suite("Sign-in flow")
@MainActor
struct SignInModelTests {
    let account = MockAccountRepository()

    func makeModel() -> SignInModel {
        SignInModel(enrollment: FakeEnrollmentService(delay: .zero), account: account, deviceName: "Test iPhone")
    }

    func code(_ code: String = "abcdefgh234567abcdefgh234567abcdef", expiresIn: TimeInterval = 600) -> String {
        EnrollmentPayload(version: 1, serverName: "home.example", enrollAddress: "home.example:8444", apiAddress: "home.example:8443",
                          serverCASHA256: Base64URL.encode(Data(repeating: 0x0f, count: 32)), code: code,
                          expiresAt: Date(timeIntervalSince1970: (Date() + expiresIn).timeIntervalSince1970.rounded(.down)))
            .encodedString()
    }

    @Test func pasteConfirmAndSignIn() async {
        let model = makeModel()
        model.codeText = code()
        model.submitTypedCode()
        guard case .confirm(let payload) = model.step else {
            Issue.record("expected confirmation, got \(model.step)")
            return
        }
        #expect(payload.serverName == "home.example")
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
        model.read(code("badcodeaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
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
