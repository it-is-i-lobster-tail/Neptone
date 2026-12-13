import Foundation
import HTTPTypes
import OpenAPIRuntime

// MARK: - The seam with Core/Transport

/// One authenticated HTTP exchange with the enrolled NeptoneD server.
///
/// This is the only thing the API layer needs from the transport. `Core/Transport` conforms
/// (mutual TLS through the loopback proxy, bearer token, engine restarts); tests and the
/// fake-server UI configuration use `FakeNeptoneServer`.
///
/// Rules for conformers:
/// * `request.path` is relative to the server root and already includes `/v1` and the query,
///   e.g. `/v1/sync?limit=200`. `scheme` and `authority` are nil: the conformer decides where
///   the server is.
/// * Return **every** HTTP response the server sent, including 3xx/4xx/5xx, unchanged. The API
///   layer reads `Problem` bodies and branches on their `code`.
/// * Throw `AuthenticatedHTTPError` only when no HTTP response came from the server.
/// * Set `serverDate` from the server's own HTTP `Date` (never a locally made-up value); it
///   feeds the 30-day offline rule.
protocol AuthenticatedHTTP: Sendable {
    func send(_ request: HTTPRequest, body: HTTPBody?) async throws -> AuthenticatedHTTPResponse
}

struct AuthenticatedHTTPResponse: Sendable {
    var response: HTTPResponse
    var body: HTTPBody?
    /// The authenticated server's clock for this response (its HTTP `Date`), or nil.
    var serverDate: Date?

    init(response: HTTPResponse, body: HTTPBody? = nil, serverDate: Date? = nil) {
        self.response = response
        self.body = body
        self.serverDate = serverDate
    }
}

/// Failures before any HTTP response arrived.
enum AuthenticatedHTTPError: Error, Hashable, Sendable {
    /// No credential on this device.
    case notEnrolled
    /// The TLS handshake failed with `certificate_expired` (or the transport knows the
    /// certificate is past `not_after`): the device must enroll again.
    case certificateExpired
    /// The server refused this device during the handshake (revoked or unknown key).
    case handshakeRefused(String)
    /// Network unreachable, timeout, proxy restart, connection reset: retry later.
    case network(String)
}

// MARK: - Response metadata

/// What the generated client doesn't expose: status, raw headers, the server date and, for
/// errors, the body. Captured per call through a task-local so concurrent calls never mix.
final class ResponseCapture: @unchecked Sendable {
    @TaskLocal static var current: ResponseCapture?

    private let lock = NSLock()
    private var _status = 0
    private var _headers = HTTPFields()
    private var _serverDate: Date?
    private var _errorBody = Data()

    var status: Int { lock.withLock { _status } }
    var headers: HTTPFields { lock.withLock { _headers } }
    var serverDate: Date? { lock.withLock { _serverDate } }
    var errorBody: Data { lock.withLock { _errorBody } }

    func record(_ response: HTTPResponse, serverDate: Date?, errorBody: Data) {
        lock.withLock {
            _status = response.status.code
            _headers = response.headerFields
            _serverDate = serverDate
            _errorBody = errorBody
        }
    }

    func header(_ name: String) -> String? {
        HTTPField.Name(name).flatMap { headers[$0] }
    }

    var problem: APIProblem {
        APIProblem(status: status, body: errorBody, headers: headers)
    }
}

/// A NeptoneD `Problem` (`{"code","request_id"}`) with its status. `code` stays an open
/// string; `kind` maps the ones the app branches on.
struct APIProblem: Error, Hashable, Sendable, CustomStringConvertible {
    var status: Int
    var code: String
    var requestID: String?
    var retryAfter: TimeInterval?

    init(status: Int, code: String, requestID: String? = nil, retryAfter: TimeInterval? = nil) {
        self.status = status
        self.code = code
        self.requestID = requestID
        self.retryAfter = retryAfter
    }

    init(status: Int, body: Data, headers: HTTPFields) {
        struct Wire: Decodable {
            var code: String?
            var request_id: String?
        }
        let wire = try? JSONDecoder().decode(Wire.self, from: body)
        self.status = status
        self.code = wire?.code ?? ""
        self.requestID = wire?.request_id ?? headers[HTTPField.Name("X-Request-ID")!]
        self.retryAfter = headers[.retryAfter].flatMap(TimeInterval.init)
    }

    var description: String {
        "HTTP \(status) \(code.isEmpty ? "(no code)" : code)" + (requestID.map { " request \($0)" } ?? "")
    }
}

// MARK: - OpenAPIRuntime transport

/// Adapts `AuthenticatedHTTP` to the generated client's `ClientTransport`.
struct NeptoneClientTransport: ClientTransport {
    let http: any AuthenticatedHTTP
    /// Error bodies larger than this are truncated (Problems are tiny).
    var errorBodyLimit = 16 * 1_024

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        let prefix = baseURL.path.hasSuffix("/") ? String(baseURL.path.dropLast()) : baseURL.path
        request.path = prefix + (request.path ?? "")
        request.scheme = nil
        request.authority = nil
        request.headerFields = Self.unescaped(request.headerFields)
        let result = try await http.send(request, body: body)

        var responseBody = result.body
        var errorBody = Data()
        if result.response.status.code >= 300, let body = result.body {
            errorBody = (try? await Data(collecting: body, upTo: errorBodyLimit)) ?? Data()
            responseBody = HTTPBody(errorBody)
        }
        ResponseCapture.current?.record(result.response, serverDate: result.serverDate, errorBody: errorBody)
        return (result.response, responseBody)
    }

    /// The generator writes header parameters URI-encoded (`*` as `%2A`, the quotes of an
    /// entity tag as `%22`), which HTTP doesn't want: `If-None-Match: %2A` is not a wildcard.
    /// No header this API sends contains a literal `%`, so decoding is lossless.
    static func unescaped(_ fields: HTTPFields) -> HTTPFields {
        var result = HTTPFields()
        for field in fields {
            let value = field.value.contains("%") ? (field.value.removingPercentEncoding ?? field.value) : field.value
            result.append(HTTPField(name: field.name, value: value))
        }
        return result
    }
}

extension Client {
    /// The listener API over an authenticated transport. The server URL only supplies the
    /// `/v1` prefix; the transport decides where the server is.
    static func neptone(_ http: any AuthenticatedHTTP) -> Client {
        Client(
            serverURL: URL(string: "https://neptoned.invalid/v1")!,
            configuration: Configuration(dateTranscoder: .iso8601),
            transport: NeptoneClientTransport(http: http)
        )
    }
}
