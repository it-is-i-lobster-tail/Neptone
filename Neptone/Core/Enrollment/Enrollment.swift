import Foundation

/// Everything a device needs to enroll with a NeptoneD server, as shown in the server's QR code
/// (NeptoneD `docs/enrollment.md`, "QR payload (version 1)").
///
/// ## Encoding (version 1)
///
///     neptone://enroll?v=1&n=<server_name>&e=<enroll host:port>&a=<api host:port>&ca=<server_ca_sha256>&c=<code>&x=<expires_at>
///
/// The keys appear in exactly this order, each exactly once, with no other keys. `ca` is
/// unpadded base64url (43 characters) of SHA-256 over the server root certificate's DER; `c` is
/// 34 characters `[a-z2-7]`; `x` is Unix seconds. Values use `[A-Za-z0-9.-_:~]`, anything else
/// (IPv6 brackets) percent-encoded. Pasted text is the same string; surrounding whitespace is
/// ignored. Parsing is strict on purpose: the payload is the root of trust for enrollment.
struct EnrollmentPayload: Hashable, Sendable {
    static let currentVersion = 1
    static let scheme = "neptone"
    static let host = "enroll"
    static let keys = ["v", "n", "e", "a", "ca", "c", "x"]

    var version: Int
    var serverName: String
    var enrollAddress: String
    var apiAddress: String
    /// SHA-256 of the server root certificate (DER), unpadded base64url. The engine pins it.
    var serverCASHA256: String
    var code: String
    var expiresAt: Date

    enum ParseError: Error, Equatable, LocalizedError {
        case unrecognizedFormat
        case unsupportedVersion(String)
        /// Missing, duplicate, unknown or out-of-order keys.
        case malformedKeys
        case invalidServerName
        case invalidAddress(String)
        case invalidFingerprint
        case invalidCode
        case invalidExpiry
        case expired

        var errorDescription: String? {
            switch self {
            case .unrecognizedFormat: "This isn’t a NeptoneD sign-in code."
            case .unsupportedVersion(let version): "This sign-in code uses version \(version), which this version of Neptone can’t read. Update Neptone and try again."
            case .malformedKeys: "This sign-in code is damaged. Copy or scan it again."
            case .invalidServerName: "The server name in this sign-in code isn’t valid."
            case .invalidAddress(let address): "“\(address)” isn’t a valid server address."
            case .invalidFingerprint: "The server certificate fingerprint is malformed."
            case .invalidCode: "The one-time code in this sign-in code is malformed."
            case .invalidExpiry: "The expiry time in this sign-in code is malformed."
            case .expired: "This sign-in code has expired. Ask for a new one."
            }
        }
    }

    // MARK: Encoding

    /// The canonical version 1 string (what the server puts in the QR code).
    func encodedString() -> String {
        "neptone://enroll?v=\(version)&n=\(Self.escape(serverName))&e=\(Self.escape(enrollAddress))&a=\(Self.escape(apiAddress))"
            + "&ca=\(serverCASHA256)&c=\(code)&x=\(Int64(expiresAt.timeIntervalSince1970))"
    }

    private static let unreserved = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:~".utf8)

    static func escape(_ value: String) -> String {
        value.utf8.map { unreserved.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    }

    // MARK: Decoding

    /// Parses a scanned or pasted code and validates it against `now`.
    static func parse(_ text: String, now: Date = Date()) throws(ParseError) -> EnrollmentPayload {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 1_024, let components = URLComponents(string: trimmed),
              components.scheme == scheme else { throw .unrecognizedFormat }
        guard components.host == host, components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil, components.path.isEmpty || components.path == "/",
              let rawQuery = components.percentEncodedQuery else { throw .unrecognizedFormat }

        // Exactly v, n, e, a, ca, c, x in that order, each once, nothing else.
        let pairs = rawQuery.split(separator: "&", omittingEmptySubsequences: false).map { pair -> (String, String?) in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), parts.count == 2 ? String(parts[1]).removingPercentEncoding : nil)
        }
        guard pairs.map(\.0) == keys else {
            if let v = pairs.first(where: { $0.0 == "v" })?.1, v != "1", pairs.filter({ $0.0 == "v" }).count == 1 {
                throw .unsupportedVersion(v)
            }
            throw .malformedKeys
        }
        let values = pairs.map(\.1)
        guard values.allSatisfy({ $0 != nil }) else { throw .malformedKeys }
        let field = { (key: String) -> String in values[keys.firstIndex(of: key)!]! }

        guard field("v") == "1" else { throw .unsupportedVersion(field("v")) }
        let serverName = field("n")
        guard isDNSName(serverName) else { throw .invalidServerName }
        let enrollAddress = field("e"), apiAddress = field("a")
        for address in [enrollAddress, apiAddress] where !HostPort.isValid(address) {
            throw .invalidAddress(address)
        }
        let fingerprint = field("ca")
        guard fingerprint.count == 43, let digest = Base64URL.decode(fingerprint), digest.count == 32,
              Base64URL.encode(digest) == fingerprint else { throw .invalidFingerprint }
        let code = field("c")
        guard code.utf8.count == 34, code.utf8.allSatisfy({ (0x61...0x7a).contains($0) || (0x32...0x37).contains($0) }) else {
            throw .invalidCode
        }
        let expiry = field("x")
        guard let seconds = Int64(expiry), seconds > 0, String(seconds) == expiry else { throw .invalidExpiry }
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(seconds))
        guard expiresAt > now else { throw .expired }

        return EnrollmentPayload(version: 1, serverName: serverName, enrollAddress: enrollAddress, apiAddress: apiAddress,
                                 serverCASHA256: fingerprint, code: code, expiresAt: expiresAt)
    }

    /// RFC 1123 host name, as NeptoneD validates `server_name`.
    static func isDNSName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 253 else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d }
        }
    }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Strict unpadded base64url.
    static func decode(_ string: String) -> Data? {
        guard !string.isEmpty, string.count % 4 != 1,
              string.utf8.allSatisfy({ ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d || $0 == 0x5f })
        else { return nil }
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

enum HostPort {
    /// `host:port` as NeptoneD's `core.ValidAddress` accepts it: a host made of
    /// `[A-Za-z0-9.-:]` (IPv6 in brackets) and a canonical port 1–65535.
    static func isValid(_ address: String) -> Bool {
        guard address.utf8.count <= 255, let separator = address.lastIndex(of: ":") else { return false }
        var host = Substring(address[..<separator])
        let port = address[address.index(after: separator)...]
        guard let number = Int(port), (1...65_535).contains(number), String(number) == port else { return false }
        if host.hasPrefix("[") || host.hasSuffix("]") {
            guard host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 else { return false }
            host = host.dropFirst().dropLast()
            guard host.contains(":") else { return false }
        } else if host.contains(":") {
            return false // unbracketed IPv6
        }
        return !host.isEmpty && host.utf8.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2e || $0 == 0x2d || $0 == 0x3a
        }
    }
}

// MARK: Service seam

/// Redeemed enrollment: who we are on the server, plus the device credential to keep in the
/// Keychain.
struct EnrollmentResult: Hashable, Sendable {
    var account: ServerAccount
    /// The encoded `DeviceCredential` (key reference, chain, pinned root). Stored only in the
    /// Keychain, never in the database.
    var credential: Data
}

enum EnrollmentError: Error, Equatable, LocalizedError {
    case rejected(String)
    case unreachable
    case untrustedServer

    var errorDescription: String? {
        switch self {
        case .rejected(let reason): reason
        case .unreachable: "Neptone couldn’t reach the server. Check that you’re on the right network and try again."
        case .untrustedServer: "The server’s certificate doesn’t match the sign-in code."
        }
    }
}

/// The seam the network transport plugs into: redeem a scanned payload for a device session.
protocol EnrollmentService: Sendable {
    func enroll(_ payload: EnrollmentPayload, deviceName: String) async throws -> EnrollmentResult
}

/// Stand-in for previews and `-useMockData`. Accepts any unexpired code except those
/// beginning with `bad`, which it rejects, so the failure path can be exercised by hand.
struct FakeEnrollmentService: EnrollmentService {
    var delay: Duration = .milliseconds(400)

    func enroll(_ payload: EnrollmentPayload, deviceName: String) async throws -> EnrollmentResult {
        try await Task.sleep(for: delay)
        guard payload.expiresAt > Date() else { throw EnrollmentError.rejected("This sign-in code has expired.") }
        guard !payload.code.lowercased().hasPrefix("bad") else {
            throw EnrollmentError.rejected("The server didn’t accept this sign-in code.")
        }
        let account = ServerAccount(
            serverName: payload.serverName,
            apiAddress: payload.apiAddress,
            deviceID: "dev_" + UUID().uuidString.lowercased(),
            grants: MediaKind.allCases.map { Grant(libraryID: "lib_\($0.rawValue)", kind: $0) }
        )
        return EnrollmentResult(account: account, credential: Data(UUID().uuidString.utf8))
    }
}
