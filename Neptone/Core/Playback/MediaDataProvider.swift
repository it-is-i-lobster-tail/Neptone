import Foundation
import UniformTypeIdentifiers

struct MediaContentInfo: Hashable, Sendable {
    /// Total length in bytes.
    var length: Int64
    /// Uniform type identifier, e.g. `public.mpeg-4-audio` or `public.mp3`.
    var contentType: String
    /// SHA-256 of the full content, when the server publishes it (strong validator).
    var digest: String?
    var isByteRangeAccessSupported = true
}

enum MediaDataError: Error, Hashable, Sendable {
    /// No transport is plugged in yet, or the device is signed out.
    case notConnected
    case outOfRange
    case corrupt(String)
    case transport(String)
}

/// The seam the network transport plugs into for media bytes.
///
/// The player never sees a network URL. `AVPlaybackEngine` routes every byte AVFoundation asks
/// for through `ResourceLoader`, which calls `read`. The download manager uses the same calls
/// (via `ProviderDownloadFetcher`) to fetch and resume by byte offset.
protocol MediaDataProvider: Sendable {
    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo
    /// Returns exactly the bytes in `range` (half-open), or throws.
    func read(_ ref: MediaRef, profile: AudioProfile, range: Range<Int64>) async throws -> Data
}

/// Used until the transport exists: every request fails as not connected.
struct UnavailableMediaDataProvider: MediaDataProvider {
    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        throw MediaDataError.notConnected
    }

    func read(_ ref: MediaRef, profile: AudioProfile, range: Range<Int64>) async throws -> Data {
        throw MediaDataError.notConnected
    }
}

/// Random-access bytes for one asset. The resource loader serves any of these.
protocol ByteSource: Sendable {
    func contentInfo() async throws -> MediaContentInfo
    func read(_ range: Range<Int64>) async throws -> Data
}

struct ProviderByteSource: ByteSource {
    let provider: any MediaDataProvider
    let ref: MediaRef
    let profile: AudioProfile

    func contentInfo() async throws -> MediaContentInfo {
        try await provider.contentInfo(for: ref, profile: profile)
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        try await provider.read(ref, profile: profile, range: range)
    }
}

/// Plain file bytes (fixtures, and the in-process fake provider used in tests).
struct FileByteSource: ByteSource {
    let url: URL

    func contentInfo() async throws -> MediaContentInfo {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return MediaContentInfo(length: Int64(size), contentType: Self.contentType(for: url))
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        let data = try handle.read(upToCount: Int(range.count)) ?? Data()
        guard data.count == range.count else { throw MediaDataError.outOfRange }
        return data
    }

    static func contentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m4a", "m4b", "mp4", "aac": UTType.mpeg4Audio.identifier
        case "mp3": UTType.mp3.identifier
        default: UTType(filenameExtension: url.pathExtension)?.identifier ?? UTType.audio.identifier
        }
    }
}
