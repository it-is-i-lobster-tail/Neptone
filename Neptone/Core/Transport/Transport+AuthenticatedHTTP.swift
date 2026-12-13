import Foundation
import HTTPTypes
import OpenAPIRuntime

/// The API layer's seam (`AuthenticatedHTTP`): one exchange with the enrolled server over the
/// engine's mutual-TLS connection.
///
/// Every HTTP response the server sent is returned unchanged, 4xx/5xx included, with its body
/// streamed. Only failures before a server response throw `AuthenticatedHTTPError`: the
/// engine's 502s (`X-Neptone-Transport-Error`) and the loopback hop. Headers pass through
/// byte-exact; `serverDate` is the server's own `Date` (`X-Neptone-Server-Date`).
extension Transport: AuthenticatedHTTP {
    /// Request bodies up to this size are sent from memory (and can be replayed after a proxy
    /// restart); larger or unknown-length bodies are streamed.
    static let bufferedRequestBodyLimit = 1 << 20

    func send(_ request: HTTPRequest, body: HTTPBody?) async throws -> AuthenticatedHTTPResponse {
        let endpoint: EngineEndpoint
        let sentPending: Bool
        do {
            endpoint = try await start()
            sentPending = isActivePending
            try checkCredentialValid()
        } catch let error as TransportError {
            throw Self.authenticatedError(error)
        }
        guard let path = request.path, path.hasPrefix("/v1/"),
              let url = URL(string: "http://127.0.0.1:\(endpoint.port)" + path) else {
            throw AuthenticatedHTTPError.network("invalid request path")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.timeoutInterval = 120
        for field in request.headerFields where !Self.droppedRequestHeaders.contains(field.name.canonicalName) {
            urlRequest.addValue(field.value, forHTTPHeaderField: field.name.rawName)
        }
        urlRequest.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")

        var replayable = true
        if let body {
            if case .known(let length) = body.length, length <= Self.bufferedRequestBodyLimit {
                urlRequest.httpBody = try await Data(collecting: body, upTo: Self.bufferedRequestBodyLimit)
            } else {
                urlRequest.httpBodyStream = Self.inputStream(from: body)
                replayable = false
            }
        }

        do {
            let response = try await exchange(urlRequest)
            // A 403 for a key this device just replaced (or was confirming) is not a
            // revocation: NeptoneD refuses the old key once the renewed one is used, and the
            // loser of two concurrent first uses of a renewed key. Replay once on the
            // current key; a real refusal answers 403 again.
            guard response.response.status.code == 403, replayable, isStale(endpoint, sentPending: sentPending),
                  let current = await endpointForReplay(), !isActivePending else { return response }
            var retry = urlRequest
            retry.url = URL(string: "http://127.0.0.1:\(current.port)" + path)
            retry.setValue("Bearer \(current.token)", forHTTPHeaderField: "Authorization")
            do {
                return try await exchange(retry)
            } catch let error as TransportError {
                throw Self.authenticatedError(error)
            }
        } catch let error as TransportError {
            // The proxy was gone (iOS tore down its socket): restart it and try once more.
            guard case .loopback = error, replayable else { throw Self.authenticatedError(error) }
            await restartAfterLoopbackFailure()
            guard let restarted = currentEndpoint else { throw Self.authenticatedError(error) }
            var retry = urlRequest
            retry.url = URL(string: "http://127.0.0.1:\(restarted.port)" + path)
            retry.setValue("Bearer \(restarted.token)", forHTTPHeaderField: "Authorization")
            do {
                return try await exchange(retry)
            } catch let error as TransportError {
                throw Self.authenticatedError(error)
            }
        }
    }

    private func exchange(_ urlRequest: URLRequest) async throws -> AuthenticatedHTTPResponse {
        let (head, chunks): (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
        do {
            (head, chunks) = try await http.stream(for: urlRequest)
        } catch let error as URLError where error.code != .cancelled {
            throw TransportError.loopback(error.localizedDescription)
        }
        // The engine's own answers: no server response arrived.
        if let message = head.value(forHTTPHeaderField: "X-Neptone-Transport-Error") {
            let kind = head.value(forHTTPHeaderField: "X-Neptone-Transport-Error-Kind") ?? "network"
            switch kind {
            case "loopback": throw TransportError.loopback(message)
            case "credential_expired": throw note(TransportError.credentialExpired)
            default: throw TransportError.upstream(kind: kind, message: message)
            }
        }

        var fields = HTTPFields()
        for (key, value) in head.allHeaderFields {
            guard let key = key as? String, let value = value as? String, let name = HTTPField.Name(key) else { continue }
            fields.append(HTTPField(name: name, value: value))
        }
        let response = HTTPResponse(status: .init(code: head.statusCode), headerFields: fields)
        let length: HTTPBody.Length = head.expectedContentLength >= 0 ? .known(head.expectedContentLength) : .unknown
        let body = HTTPBody(chunks.map { ArraySlice($0) }, length: length, iterationBehavior: .single)
        let serverDate = head.value(forHTTPHeaderField: "X-Neptone-Server-Date").flatMap(Transport.parseHTTPDate)
        return AuthenticatedHTTPResponse(response: response, body: body, serverDate: serverDate)
    }

    /// Hop-by-hop and loopback-only headers the API layer must not set.
    static let droppedRequestHeaders: Set<String> = ["authorization", "host", "connection", "transfer-encoding", "content-length"]

    static func authenticatedError(_ error: TransportError) -> AuthenticatedHTTPError {
        switch error {
        case .notEnrolled: .notEnrolled
        case .credentialExpired: .certificateExpired
        case .upstream("tls", let message): .handshakeRefused(message)
        case .upstream(_, let message): .network(message)
        case .loopback(let message): .network(message)
        case .engine(let failure) where failure.kind == .credentialExpired: .certificateExpired
        case .engine(let failure): .network(failure.message)
        default: .network(error.localizedDescription)
        }
    }

    /// Streams an `HTTPBody` into a bound stream pair for `URLRequest.httpBodyStream`.
    nonisolated static func inputStream(from body: HTTPBody) -> InputStream {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 64 * 1_024, inputStream: &input, outputStream: &output)
        let sink = UncheckedOutput(stream: output!)
        Thread.detachNewThread {
            sink.stream.open()
            defer { sink.stream.close() }
            let semaphore = DispatchSemaphore(value: 0)
            let chunks = ChunkQueue()
            Task {
                do {
                    for try await chunk in body { chunks.push(Array(chunk)); semaphore.signal() }
                } catch {}
                chunks.finish()
                semaphore.signal()
            }
            while true {
                semaphore.wait()
                guard let chunk = chunks.pop() else { if chunks.isFinished { return } else { continue } }
                var offset = 0
                while offset < chunk.count {
                    let written = chunk[offset...].withUnsafeBufferPointer { sink.stream.write($0.baseAddress!, maxLength: $0.count) }
                    if written <= 0 { return }
                    offset += written
                }
            }
        }
        return input!
    }
}

private struct UncheckedOutput: @unchecked Sendable { let stream: OutputStream }

private final class ChunkQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [[UInt8]] = []
    private var finished = false
    var isFinished: Bool { lock.withLock { finished && chunks.isEmpty } }
    func push(_ chunk: [UInt8]) { lock.withLock { chunks.append(chunk) } }
    func pop() -> [UInt8]? { lock.withLock { chunks.isEmpty ? nil : chunks.removeFirst() } }
    func finish() { lock.withLock { finished = true } }
}
