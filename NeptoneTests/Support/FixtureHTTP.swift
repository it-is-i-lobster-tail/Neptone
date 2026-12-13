import Foundation
import HTTPTypes
import OpenAPIRuntime
@testable import Neptone

/// Serves responses recorded from a running NeptoneD (`NeptoneTests/Fixtures/NeptoneD`).
/// Routes are path patterns where `*` matches one segment; the query is ignored.
struct FixtureHTTP: AuthenticatedHTTP {
    struct Route: Sendable {
        var method: HTTPRequest.Method
        var pattern: [String]
        var status: Int
        var file: String
    }

    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/NeptoneD", directoryHint: .isDirectory)

    static let serverDate = Date(timeIntervalSince1970: 1_797_155_800)

    var routes: [Route]

    init(_ routes: [(String, Int, String)]) {
        self.routes = routes.map { spec in
            let parts = spec.0.split(separator: " ", maxSplits: 1).map(String.init)
            return Route(method: HTTPRequest.Method(parts[0])!, pattern: parts[1].split(separator: "/").map(String.init), status: spec.1, file: spec.2)
        }
    }

    static func data(_ file: String) throws -> Data {
        try Data(contentsOf: directory.appending(path: file))
    }

    func send(_ request: HTTPRequest, body: HTTPBody?) async throws -> AuthenticatedHTTPResponse {
        let path = (request.path ?? "").split(separator: "?").first.map(String.init) ?? ""
        let segments = path.split(separator: "/").map(String.init)
        guard let route = routes.first(where: { $0.method == request.method && FakeNeptoneServer.match(segments, $0.pattern) != nil }) else {
            var fields = HTTPFields()
            fields[.contentType] = "application/json"
            return AuthenticatedHTTPResponse(response: HTTPResponse(status: .notFound, headerFields: fields), body: HTTPBody(#"{"code":"not_found","request_id":"x"}"#), serverDate: Self.serverDate)
        }
        var fields = HTTPFields()
        fields[.contentType] = "application/json"
        let data = try Self.data(route.file)
        // Resources with a revision carry it as their entity tag, as the server does.
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let revision = object["revision"] as? String {
            fields[.eTag] = "\"\(revision)\""
        }
        return AuthenticatedHTTPResponse(
            response: HTTPResponse(status: .init(code: route.status), headerFields: fields),
            body: HTTPBody(data),
            serverDate: Self.serverDate
        )
    }
}
