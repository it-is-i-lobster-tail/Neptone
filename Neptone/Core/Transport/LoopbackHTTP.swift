import Foundation

/// The hop from the app to the engine's loopback proxy. Production uses `URLSession`; tests
/// substitute a scripted server.
protocol LoopbackHTTP: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse)
    /// The response head as soon as it arrives, then the body in chunks as the network
    /// delivers them (never buffered whole). Cancelling the stream cancels the request.
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
}

struct URLSessionLoopback: LoopbackHTTP {
    let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:] // never send loopback traffic to a proxy
        configuration.timeoutIntervalForRequest = 60
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TransportError.loopback("not HTTP") }
        return (data, http)
    }

    func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TransportError.loopback("not HTTP") }
        return (bytes, http)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let delegate = StreamingDelegate()
        let task = session.dataTask(with: request)
        task.delegate = delegate
        let (body, continuation) = AsyncThrowingStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        delegate.body = continuation
        continuation.onTermination = { _ in task.cancel() }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (head: CheckedContinuation<HTTPURLResponse, any Error>) in
                delegate.setHead(head)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return (response, body)
    }
}

/// Bridges one data task's delegate callbacks to a response continuation and a body stream.
private final class StreamingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var head: CheckedContinuation<HTTPURLResponse, any Error>?
    var body: AsyncThrowingStream<Data, any Error>.Continuation?

    func setHead(_ continuation: CheckedContinuation<HTTPURLResponse, any Error>) {
        lock.withLock { head = continuation }
    }

    private func takeHead() -> CheckedContinuation<HTTPURLResponse, any Error>? {
        lock.withLock {
            defer { head = nil }
            return head
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else {
            takeHead()?.resume(throwing: TransportError.loopback("not HTTP"))
            return .cancel
        }
        takeHead()?.resume(returning: http)
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        body?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let head = takeHead() {
            head.resume(throwing: error ?? TransportError.loopback("no response"))
        }
        if let error { body?.finish(throwing: error) } else { body?.finish() }
    }
}
