import Foundation

/// What the transport needs from a TLS engine. The production engine is NeptoneD's Go TLS code
/// (`GoTransportEngine`); a swift-nio-ssl engine is the documented plan B and would implement
/// the same protocol. Engines never weaken the profile: every failure is reported, never
/// retried with other settings.
protocol TransportEngine: Sendable {
    var version: String { get }

    /// Trust-order steps 3–5 of enrollment: connect to the enrollment listener with the server
    /// root pinned by its SHA-256, post the redeem request, verify the response.
    /// Blocking; call off the main actor.
    func enroll(_ request: EngineEnrollRequest) throws(EngineFailure) -> EngineEnrollResult

    /// Starts a loopback proxy to the main listener presenting `credential`, signing with `key`.
    func start(_ configuration: EngineConfiguration, key: any DeviceKey) throws(EngineFailure) -> EngineEndpoint
    func setMediaPorts(_ ports: MediaPorts, on endpoint: EngineEndpoint)
    func stop(_ endpoint: EngineEndpoint)
    func closeIdleConnections(_ endpoint: EngineEndpoint)

    /// Checks a renewal response (server root byte-identical to the pinned one; chain is a
    /// device credential for `publicKey`, `deviceURI`, `notAfter`).
    func verifyIssued(_ request: EngineVerifyRequest) throws(EngineFailure)
}

struct EngineEnrollRequest: Encodable, Sendable {
    var server_name: String
    var enroll_address: String
    var api_address: String
    var server_ca_sha256: String
    var code: String
    var expires_at: Int64
    var csr_pem: String
    var public_key: String
    var connect: String?
    var timeout_ms: Int?
}

struct EngineEnrollResult: Decodable, Sendable {
    struct Response: Decodable, Sendable {
        var device_id: String
        var account_id: String
        var device_uri: String
        var certificate_chain_pem: String
        var server_ca_pem: String
        var api_address: String
        var server_name: String
        var not_after: Int64
    }

    var status: Int
    var response: Response
    var root_pem: String
}

struct EngineConfiguration: Encodable, Sendable {
    var media_ports = MediaPorts()
    var api_address: String
    var server_name: String
    var root_pem: String
    var chain_pem: String
    var device_uri: String
    var public_key: String
    var connect: String?
    var port: Int?
    var token: String?

    init(credential: DeviceCredential, connect: String? = nil, port: Int?, token: String) {
        api_address = credential.apiAddress
        server_name = credential.serverName
        root_pem = credential.rootPEM
        chain_pem = credential.chainPEM
        device_uri = credential.deviceURI
        public_key = credential.publicKey.base64EncodedString()
        self.connect = connect
        self.port = port
        self.token = token
    }
}

struct EngineVerifyRequest: Encodable, Sendable {
    var chain_pem: String
    var server_ca_pem: String
    var pinned_root_pem: String
    var public_key: String
    var device_uri: String
    var not_after: Int64
}

struct EngineEndpoint: Hashable, Sendable {
    var handle: Int
    var port: Int
    var token: String
    var notAfter: Date
}

/// An engine failure, as reported by the engine.
struct EngineFailure: Error, Hashable, Sendable, Decodable {
    enum Kind: String, Decodable, Sendable {
        case invalidInput = "invalid_input"
        case network
        case tls
        case untrustedServer = "untrusted_server"
        case http
        case verify
        case credentialExpired = "credential_expired"
        case `internal`
    }

    var kind: Kind
    var message: String
    var status: Int?
    var code: String?
    var requestID: String?

    enum CodingKeys: String, CodingKey {
        case kind, message, status, code
        case requestID = "request_id"
    }

    init(kind: Kind, message: String, status: Int? = nil, code: String? = nil, requestID: String? = nil) {
        self.kind = kind
        self.message = message
        self.status = status
        self.code = code
        self.requestID = requestID
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? c.decode(Kind.self, forKey: .kind)) ?? .internal
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        status = try c.decodeIfPresent(Int.self, forKey: .status)
        code = try c.decodeIfPresent(String.self, forKey: .code)
        requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
    }
}
