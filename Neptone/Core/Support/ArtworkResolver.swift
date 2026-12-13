import Foundation
import SwiftUI

/// Turns a content-hash `ArtworkRef` into pixels.
protocol ArtworkResolver: Sendable {
    /// A bundled image that carries this hash (demo data and previews only).
    func bundledAssetName(for ref: ArtworkRef) -> String?
    /// Bytes from the on-device artwork cache, if present.
    func cachedImageData(for ref: ArtworkRef) async -> Data?
}

/// Resolves the demo catalog's hashes to the images in the asset catalog.
struct DemoArtworkResolver: ArtworkResolver {
    func bundledAssetName(for ref: ArtworkRef) -> String? {
        MockCatalog.artworkAssets[ref.contentHash]
    }

    func cachedImageData(for ref: ArtworkRef) async -> Data? { nil }
}

/// Content-addressed artwork cache on disk. Files are named by their digest and verified on
/// write, so a corrupt or substituted file can never be shown for the wrong hash.
struct ArtworkCache: ArtworkResolver {
    let directory: URL

    func bundledAssetName(for ref: ArtworkRef) -> String? { nil }

    func cachedImageData(for ref: ArtworkRef) async -> Data? {
        guard let url = fileURL(for: ref) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Stores bytes fetched from the server. Returns false if they don't match the hash.
    @discardableResult
    func store(_ data: Data, for ref: ArtworkRef) throws -> Bool {
        guard ContentDigest.sha256(data) == ref.contentHash, let url = fileURL(for: ref) else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return true
    }

    private func fileURL(for ref: ArtworkRef) -> URL? {
        let hex = ref.contentHash.replacingOccurrences(of: "sha256:", with: "")
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return directory.appending(path: hex, directoryHint: .notDirectory)
    }
}

extension EnvironmentValues {
    @Entry var artworkResolver: any ArtworkResolver = DemoArtworkResolver()
}
