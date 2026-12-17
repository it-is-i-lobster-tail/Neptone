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
            case .unrecognizedFormat: "This isn’t a MediaVault sign-in code."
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
    ///
    /// A port of NeptoneD's `enroll.ParseQR`: the exact prefix, exactly the seven keys in order,
    /// and every value in canonical form (what `encodedString()` produces: characters that may
    /// appear literally are never percent-encoded, others use upper-case hex). Only whitespace
    /// around pasted text is ignored.
    static func parse(_ text: String, now: Date = Date()) throws(ParseError) -> EnrollmentPayload {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "neptone://enroll?"
        guard trimmed.hasPrefix("neptone://") else { throw .unrecognizedFormat }
        guard trimmed.utf8.count <= 1_024, trimmed.hasPrefix(prefix),
              !trimmed.contains(where: { $0 == "#" || $0 == "+" || $0 == " " }) else { throw .unrecognizedFormat }

        let parts = trimmed.dropFirst(prefix.count).split(separator: "&", omittingEmptySubsequences: false)
        guard parts.count == keys.count else { throw .malformedKeys }
        var values: [String: String] = [:]
        for (part, key) in zip(parts, keys) {
            guard let equals = part.firstIndex(of: "="), part[..<equals] == key else { throw .malformedKeys }
            let raw = String(part[part.index(after: equals)...])
            guard let value = canonicalUnescape(raw) else { throw .malformedKeys }
            values[key] = value
        }
        guard values["v"] == "1" else { throw .unsupportedVersion(values["v"] ?? "") }

        let serverName = values["n"]!
        guard isDNSName(serverName) else { throw .invalidServerName }
        let enrollAddress = values["e"]!, apiAddress = values["a"]!
        for address in [enrollAddress, apiAddress] where !HostPort.isValid(address) {
            throw .invalidAddress(address)
        }
        let fingerprint = values["ca"]!
        guard fingerprint.count == 43, let digest = Base64URL.decode(fingerprint), digest.count == 32,
              Base64URL.encode(digest) == fingerprint else { throw .invalidFingerprint }
        let code = values["c"]!
        guard code.utf8.count == 34, code.utf8.allSatisfy({ (0x61...0x7a).contains($0) || (0x32...0x37).contains($0) }) else {
            throw .invalidCode
        }
        let expiry = values["x"]!
        guard let seconds = Int64(expiry), seconds > 0, String(seconds) == expiry else { throw .invalidExpiry }
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(seconds))
        guard expiresAt > now else { throw .expired }

        return EnrollmentPayload(version: 1, serverName: serverName, enrollAddress: enrollAddress, apiAddress: apiAddress,
                                 serverCASHA256: fingerprint, code: code, expiresAt: expiresAt)
    }

    /// Percent-decodes `raw` and returns the value only if `escape(value) == raw`, i.e. the
    /// encoding is the canonical one. Nil for malformed escapes or non-UTF-8 values.
    static func canonicalUnescape(_ raw: String) -> String? {
        var bytes: [UInt8] = []
        var iterator = Array(raw.utf8).makeIterator()
        func hex(_ c: UInt8?) -> UInt8? {
            switch c {
            case let c? where c >= 0x30 && c <= 0x39: c - 0x30
            case let c? where c >= 0x41 && c <= 0x46: c - 0x41 + 10
            case let c? where c >= 0x61 && c <= 0x66: c - 0x61 + 10
            default: nil
            }
        }
        while let byte = iterator.next() {
            if byte == 0x25 {
                guard let high = hex(iterator.next()), let low = hex(iterator.next()) else { return nil }
                bytes.append(high << 4 | low)
            } else {
                bytes.append(byte)
            }
        }
        guard let value = String(validating: bytes, as: UTF8.self), escape(value) == raw else { return nil }
        return value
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

#if DEBUG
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
#endif
