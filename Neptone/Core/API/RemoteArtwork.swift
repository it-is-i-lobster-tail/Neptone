import Foundation
import OpenAPIRuntime

/// Artwork from `GET /v1/artwork/{hash}?size=` with a disk cache keyed by hash and size.
///
/// The hash names the *original* artwork; the server only stores JPEG renditions, so the
/// cached bytes are checked against the rendition's strong ETag (`"<hash>-<size>"`) and the
/// JPEG signature rather than the hash itself. Concurrent requests for one image share a fetch.
actor RemoteArtworkLoader: ArtworkResolver {
    static let defaultSize = 600

    private let api: NeptoneAPI
    private let directory: URL
    private let size: Int
    private var inFlight: [String: Task<Data?, Never>] = [:]

    init(http: any AuthenticatedHTTP, directory: URL, size: Int = RemoteArtworkLoader.defaultSize) {
        api = NeptoneAPI(http: http)
        self.directory = directory
        self.size = size
    }

    nonisolated func bundledAssetName(for ref: ArtworkRef) -> String? { nil }

    func cachedImageData(for ref: ArtworkRef) async -> Data? {
        guard let hex = Self.hex(ref) else { return nil }
        let url = fileURL(hex)
        if let data = try? Data(contentsOf: url) { return data }
        if let task = inFlight[hex] { return await task.value }
        let task = Task { [api, size] () -> Data? in
            guard let data = try? await Self.fetch(api: api, hex: hex, size: size) else { return nil }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return data
        }
        inFlight[hex] = task
        let data = await task.value
        inFlight[hex] = nil
        return data
    }

    /// Removes cached images (sign-out).
    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func fetch(api: NeptoneAPI, hex: String, size: Int) async throws -> Data? {
        let payload = Operations.GetArtwork.Input.Query.SizePayload(rawValue: size) ?? ._600
        let (output, capture) = try await api.call { client in
            try await client.getArtwork(path: .init(hash: hex), query: .init(size: payload))
        }
        guard case .ok(let ok) = output, case .jpeg(let body) = ok.body else { return nil }
        let data = try await Data(collecting: body, upTo: 8 * 1_024 * 1_024)
        if let etag = capture.header("ETag"), etag != "\"\(hex)-\(payload.rawValue)\"" { return nil }
        guard data.starts(with: [0xFF, 0xD8, 0xFF]) else { return nil }
        return data
    }

    private func fileURL(_ hex: String) -> URL {
        directory.appending(path: String(hex.prefix(2)), directoryHint: .isDirectory)
            .appending(path: "\(hex)-\(size).jpg", directoryHint: .notDirectory)
    }

    static func hex(_ ref: ArtworkRef) -> String? {
        let hex = ref.contentHash.replacingOccurrences(of: "sha256:", with: "")
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return hex
    }
}
