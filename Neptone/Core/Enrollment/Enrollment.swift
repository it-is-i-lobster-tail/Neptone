import Foundation

/// Everything a device needs to enroll with a NeptoneD server, as shown in the server's QR code.
///
/// ## Encoding (version 1)
///
///     neptone://enroll?v=1&d=<base64url(JSON)>
///
/// `d` is unpadded base64url (RFC 4648 §5) of a UTF-8 JSON object:
///
///     {"server_name":"Home","enroll_address":"neptone.example.net:8443",
///      "api_address":"neptone.example.net:8443",
///      "server_ca_sha256":"<64 lowercase hex>","code":"<one-time code>",
///      "expires_at":1765584000}
///
/// `expires_at` is integer Unix seconds. Addresses are `host:port` with no scheme, path or
/// credentials; IPv6 hosts are bracketed. Unknown JSON keys are ignored so the server can add
/// optional fields within a version; a new required field means a new `v`. When pasted as
/// text, the bare base64url string or the raw JSON object is also accepted.
struct EnrollmentPayload: Hashable, Sendable {
    static let currentVersion = 1
    static let scheme = "neptone"
    static let host = "enroll"

    var version: Int
    var serverName: String
    var enrollAddress: String
    var apiAddress: String
    /// SHA-256 of the server CA certificate (DER), lowercase hex. The transport pins this.
    var serverCASHA256: String
    var code: String
    var expiresAt: Date

    enum ParseError: Error, Equatable, LocalizedError {
        case unrecognizedFormat
        case unsupportedVersion(Int)
        case missingField(String)
        case invalidAddress(String)
        case invalidFingerprint
        case expired

        var errorDescription: String? {
            switch self {
            case .unrecognizedFormat: "This isn’t a NeptoneD sign-in code."
            case .unsupportedVersion(let version): "This sign-in code uses version \(version), which this version of Neptone can’t read. Update Neptone and try again."
            case .missingField(let field): "The sign-in code is missing “\(field)”."
            case .invalidAddress(let address): "“\(address)” isn’t a valid server address."
            case .invalidFingerprint: "The server certificate fingerprint is malformed."
            case .expired: "This sign-in code has expired. Ask for a new one."
            }
        }
    }

    // MARK: Encoding

    func encodedURL() -> URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        components.queryItems = [
            URLQueryItem(name: "v", value: String(version)),
            URLQueryItem(name: "d", value: Base64URL.encode(jsonData()))
        ]
        return components.url!
    }

    func jsonData() -> Data {
        let wire = Wire(
            server_name: serverName,
            enroll_address: enrollAddress,
            api_address: apiAddress,
            server_ca_sha256: serverCASHA256,
            code: code,
            expires_at: Int64(expiresAt.timeIntervalSince1970)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(wire)) ?? Data()
    }

    // MARK: Decoding

    /// Parses a scanned or pasted code and validates it against `now`.
    static func parse(_ text: String, now: Date = Date()) throws(ParseError) -> EnrollmentPayload {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let json: Data
        let version: Int

        if let components = URLComponents(string: trimmed), components.scheme?.lowercased() == scheme {
            guard components.host?.lowercased() == host else { throw .unrecognizedFormat }
            let items = components.queryItems ?? []
            guard let versionText = items.first(where: { $0.name == "v" })?.value,
                  let parsedVersion = Int(versionText) else { throw .missingField("v") }
            guard parsedVersion == currentVersion else { throw .unsupportedVersion(parsedVersion) }
            guard let encoded = items.first(where: { $0.name == "d" })?.value,
                  let decoded = Base64URL.decode(encoded) else { throw .missingField("d") }
            json = decoded
            version = parsedVersion
        } else if trimmed.hasPrefix("{") {
            json = Data(trimmed.utf8)
            version = currentVersion
        } else if let decoded = Base64URL.decode(trimmed), decoded.first == UInt8(ascii: "{") {
            json = decoded
            version = currentVersion
        } else {
            throw .unrecognizedFormat
        }

        let wire: PartialWire
        do {
            wire = try JSONDecoder().decode(PartialWire.self, from: json)
        } catch {
            throw .unrecognizedFormat
        }
        if let embedded = wire.v, embedded != currentVersion { throw .unsupportedVersion(embedded) }

        func required(_ value: String?, _ name: String) throws(ParseError) -> String {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                throw .missingField(name)
            }
            return value
        }

        let serverName = try required(wire.server_name, "server_name")
        let enrollAddress = try required(wire.enroll_address, "enroll_address")
        let apiAddress = try required(wire.api_address, "api_address")
        let fingerprint = try required(wire.server_ca_sha256, "server_ca_sha256").lowercased()
        let code = try required(wire.code, "code")
        guard let expiresAtSeconds = wire.expires_at else { throw .missingField("expires_at") }

        for address in [enrollAddress, apiAddress] where !HostPort.isValid(address) {
            throw .invalidAddress(address)
        }
        guard fingerprint.count == 64, fingerprint.allSatisfy(\.isHexDigit) else { throw .invalidFingerprint }

        let expiresAt = Date(timeIntervalSince1970: TimeInterval(expiresAtSeconds))
        guard expiresAt > now else { throw .expired }

        return EnrollmentPayload(
            version: version,
            serverName: serverName,
            enrollAddress: enrollAddress,
            apiAddress: apiAddress,
            serverCASHA256: fingerprint,
            code: code,
            expiresAt: expiresAt
        )
    }

    private struct Wire: Encodable {
        let server_name: String
        let enroll_address: String
        let api_address: String
        let server_ca_sha256: String
        let code: String
        let expires_at: Int64
    }

    private struct PartialWire: Decodable {
        let v: Int?
        let server_name: String?
        let enroll_address: String?
        let api_address: String?
        let server_ca_sha256: String?
        let code: String?
        let expires_at: Int64?
    }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) -> Data? {
        guard !string.isEmpty,
              string.allSatisfy({ $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII || $0 == "-" || $0 == "_" || $0 == "=" })
        else { return nil }
        var base64 = string
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

enum HostPort {
    /// `host:port`, where host is a DNS name, dotted IPv4 or bracketed IPv6.
    static func isValid(_ address: String) -> Bool {
        guard !address.contains("/"), !address.contains("@"), !address.contains(where: \.isWhitespace),
              let separator = address.lastIndex(of: ":") else { return false }
        let host = address[..<separator]
        guard let port = Int(address[address.index(after: separator)...]), (1...65_535).contains(port),
              !host.isEmpty else { return false }

        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), host.count > 2 else { return false }
            return host.dropFirst().dropLast().allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            (1...63).contains(label.count)
                && label.first != "-" && label.last != "-"
                && label.allSatisfy { ($0.isLetter || $0.isNumber) && $0.isASCII || $0 == "-" }
        }
    }
}

// MARK: Service seam

/// Redeemed enrollment: who we are on the server, plus the device credential to keep in the
/// Keychain. The generated client implements the real exchange.
struct EnrollmentResult: Hashable, Sendable {
    var account: ServerAccount
    /// Opaque refresh credential. Stored only in the Keychain, never in the database.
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

/// Stand-in until the generated client exists. Accepts any unexpired code except those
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
