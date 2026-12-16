import Foundation

/// Streams a publisher's audio straight into the encrypted download writer.
struct PublicPodcastTransfer: AsyncSequence, Sendable {
    let info: MediaContentInfo
    let bytes: URLSession.AsyncBytes

    static func open(_ url: URL) async throws -> Self {
        guard url.scheme == "https" else { throw URLError(.unsupportedURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url?.scheme == "https", response.expectedContentLength > 0,
              let mime = response.mimeType, mime.hasPrefix("audio/") || mime == "application/octet-stream" else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        return Self(info: MediaContentInfo(
            length: response.expectedContentLength, contentType: ServerDownloadFetcher.contentType(mime),
            isByteRangeAccessSupported: false
        ), bytes: bytes)
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(bytes: bytes.makeAsyncIterator(), remaining: info.length)
    }

    struct Iterator: AsyncIteratorProtocol {
        var bytes: URLSession.AsyncBytes.AsyncIterator
        var remaining: Int64

        mutating func next() async throws -> Data? {
            var chunk = Data(capacity: 64 * 1024)
            while chunk.count < 64 * 1024, let byte = try await bytes.next() {
                guard remaining > 0 else { throw MediaDataError.outOfRange }
                remaining -= 1
                chunk.append(byte)
            }
            guard chunk.count == 64 * 1024 || remaining == 0 else { throw MediaDataError.outOfRange }
            return chunk.isEmpty ? nil : chunk
        }
    }
}
