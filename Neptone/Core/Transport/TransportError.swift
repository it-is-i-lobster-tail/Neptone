import Foundation

/// NeptoneD's error body: `{"code": "...", "request_id": "..."}`.
struct ServerProblem: Hashable, Sendable, Decodable {
    var code: String
    var requestID: String?

    enum CodingKeys: String, CodingKey {
        case code
        case requestID = "request_id"
    }
}

/// Everything that can go wrong between the app and the server. The transport fails closed:
/// none of these is ever answered by retrying with a weaker connection.
enum TransportError: Error, Hashable, Sendable {
    /// No device credential: the device must enroll.
    case notEnrolled
    /// The certificate expired (locally, or the server said `device_expired`). An expired
    /// certificate cannot renew; the device must enroll again with a new code.
    case credentialExpired
    /// `403 device_denied`: revoked, unbound or wrong root. Downloads must be erased.
    case deviceDenied
    /// `403 account_disabled`: the operator disabled the account; access may return.
    case accountDisabled
    /// The engine could not reach or authenticate the server (`502` with
    /// `X-Neptone-Transport-Error`). `kind` is `tls`, `network` or `cancelled`.
    case upstream(kind: String, message: String)
    /// Any other server error status, with its problem body when there is one.
    case server(status: Int, problem: ServerProblem?)
    /// The engine refused to start or verify (e.g. a malformed or mismatched credential).
    case engine(EngineFailure)
    /// The in-process loopback hop failed (proxy not running, token refused).
    case loopback(String)
    /// The server's response broke the contract.
    case invalidResponse(String)

    var isTransient: Bool {
        switch self {
        case .upstream(let kind, _): kind != "tls"
        case .loopback: true
        case .server(let status, _): status == 429 || status >= 500
        default: false
        }
    }

    /// Maps a loopback response to an error, or nil for 2xx/3xx.
    static func from(status: Int, headers: [AnyHashable: Any], body: Data) -> TransportError? {
        guard status >= 400 else { return nil }
        let header = { (name: String) -> String? in
            headers.first { ($0.key as? String)?.caseInsensitiveCompare(name) == .orderedSame }?.value as? String
        }
        if let message = header("X-Neptone-Transport-Error") {
            switch header("X-Neptone-Transport-Error-Kind") ?? "network" {
            case "loopback": return .loopback(message)
            // NeptoneD rejects an expired device certificate in the TLS handshake
            // (certificate_expired alert); the engine reports it as its own kind.
            case "credential_expired": return .credentialExpired
            case let kind: return .upstream(kind: kind, message: message)
            }
        }
        let problem = try? JSONDecoder().decode(ServerProblem.self, from: body)
        if status == 403 {
            switch problem?.code {
            case "device_expired": return .credentialExpired // older servers
            case "device_denied": return .deviceDenied
            case "account_disabled": return .accountDisabled
            default: break
            }
        }
        return .server(status: status, problem: problem)
    }
}

extension TransportError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .notEnrolled: "This iPhone isn’t signed into MediaVault."
        case .credentialExpired: "This iPhone’s sign-in has expired. Sign into MediaVault again with a new code from the server."
        case .deviceDenied: "The server removed this iPhone."
        case .accountDisabled: "Your account on this server is disabled."
        case .upstream(let kind, _) where kind == "tls": "The server’s identity couldn’t be verified."
        case .upstream: "Neptone couldn’t reach the server."
        case .server(let status, let problem): "The server returned an error (\(problem?.code ?? String(status)))."
        case .engine(let failure): "Secure connection error: \(failure.message)"
        case .loopback: "Neptone’s secure connection stopped unexpectedly. Try again."
        case .invalidResponse(let detail): "The server sent an unexpected response (\(detail))."
        }
    }
}
