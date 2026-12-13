import Foundation
import UniformTypeIdentifiers

/// Where each kind of media is served (NeptoneD `api/neptone.yaml`). For audiobooks the ref's
/// id is the *track* id: a multi-track book is played track by track.
enum MediaRoute {
    static func path(for ref: MediaRef) -> String {
        let id = ref.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? ref.id
        switch ref.kind {
        case .audiobooks: return "/v1/tracks/\(id)/audio"
        case .podcasts: return "/v1/episodes/\(id)/audio"
        case .music: return "/v1/music/tracks/\(id)/audio"
        }
    }

    /// `profile` is omitted for the original file (the only profile served today).
    static func query(for profile: AudioProfile) -> [URLQueryItem] {
        profile == .original ? [] : [URLQueryItem(name: "profile", value: profile.rawValue)]
    }

    static func contentType(_ mime: String?) -> String {
        guard let mime = mime?.split(separator: ";").first.map({ $0.trimmingCharacters(in: .whitespaces) }) else {
            return UTType.audio.identifier
        }
        switch mime.lowercased() {
        case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac", "audio/m4b": return UTType.mpeg4Audio.identifier
        case "audio/mpeg", "audio/mp3": return UTType.mp3.identifier
        default: return UTType(mimeType: mime)?.identifier ?? UTType.audio.identifier
        }
    }
}

/// Media bytes over the transport: one byte range per request, validated against the strong
/// ETag the server publishes (`If-Match`), so bytes from two revisions are never mixed.
actor TransportMediaDataProvider: MediaDataProvider {
    private let transport: Transport
    private var infos: [String: (info: MediaContentInfo, etag: String?)] = [:]

    init(transport: Transport) {
        self.transport = transport
    }

    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        try await cachedInfo(ref, profile).info
    }

    func read(_ ref: MediaRef, profile: AudioProfile, range: Range<Int64>) async throws -> Data {
        guard !range.isEmpty else { return Data() }
        let (info, etag) = try await cachedInfo(ref, profile)
        guard range.lowerBound >= 0, range.upperBound <= info.length else { throw MediaDataError.outOfRange }
        var headers = ["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"]
        if let etag { headers["If-Match"] = etag }
        let response: Transport.Response
        do {
            response = try await transport.send(Transport.Request("GET", MediaRoute.path(for: ref), query: MediaRoute.query(for: profile), headers: headers))
        } catch let error as TransportError {
            if case .server(412, _) = error { infos[key(ref, profile)] = nil }
            throw Self.map(error)
        }
        guard response.status == 206, response.body.count == range.count else {
            throw MediaDataError.corrupt("expected \(range.count) bytes (206), got \(response.body.count) (\(response.status))")
        }
        if let etag, let served = response.header("ETag"), served != etag {
            infos[key(ref, profile)] = nil
            throw MediaDataError.corrupt("media changed while reading")
        }
        return response.body
    }

    private func key(_ ref: MediaRef, _ profile: AudioProfile) -> String { "\(ref)#\(profile.rawValue)" }

    private func cachedInfo(_ ref: MediaRef, _ profile: AudioProfile) async throws -> (info: MediaContentInfo, etag: String?) {
        if let cached = infos[key(ref, profile)] { return cached }
        // A one-byte range tells us the total length, type and validator in one round trip.
        let response: Transport.Response
        do {
            response = try await transport.send(Transport.Request("GET", MediaRoute.path(for: ref), query: MediaRoute.query(for: profile), headers: ["Range": "bytes=0-0"]))
        } catch let error as TransportError {
            throw Self.map(error)
        }
        let length: Int64
        if response.status == 206, let range = response.header("Content-Range"),
           let total = range.split(separator: "/").last.flatMap({ Int64($0) }) {
            length = total
        } else if response.status == 200 {
            length = Int64(response.body.count)
        } else {
            throw MediaDataError.corrupt("unexpected status \(response.status)")
        }
        let etag = response.header("ETag")
        let digest = etag.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"W/")) }
        let info = MediaContentInfo(length: length, contentType: MediaRoute.contentType(response.header("Content-Type")),
                                    digest: digest, isByteRangeAccessSupported: response.header("Accept-Ranges") != "none")
        infos[key(ref, profile)] = (info, etag)
        return (info, etag)
    }

    static func map(_ error: TransportError) -> MediaDataError {
        switch error {
        case .notEnrolled, .credentialExpired, .deviceDenied, .accountDisabled: .notConnected
        case .server(416, _): .outOfRange
        case .server(412, _): .corrupt("media changed on the server")
        default: .transport(error.localizedDescription)
        }
    }
}

/// Downloads stream one ranged GET from the resume offset to the end, instead of many small
/// range requests, pinned to the revision first seen (`If-Match`).
struct TransportDownloadFetcher: DownloadFetcher {
    let transport: Transport
    let media: TransportMediaDataProvider
    var chunkSize = 256 * 1_024

    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        try await media.contentInfo(for: ref, profile: profile)
    }

    func bytes(for ref: MediaRef, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error> {
        let transport = transport
        let media = media
        let chunkSize = chunkSize
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard offset < length else { continuation.finish(); return }
                    let info = try await media.contentInfo(for: ref, profile: profile)
                    guard info.length == length else { throw MediaDataError.corrupt("length changed") }
                    var headers = ["Range": "bytes=\(offset)-\(length - 1)"]
                    if let digest = info.digest { headers["If-Match"] = "\"\(digest)\"" }
                    let (bytes, response) = try await transport.bytes(
                        Transport.Request("GET", MediaRoute.path(for: ref), query: MediaRoute.query(for: profile), headers: headers))
                    guard response.status == 206 || (response.status == 200 && offset == 0) else {
                        throw MediaDataError.corrupt("unexpected status \(response.status)")
                    }
                    var buffer = Data()
                    buffer.reserveCapacity(chunkSize)
                    var received: Int64 = 0
                    for try await byte in bytes {
                        buffer.append(byte)
                        if buffer.count >= chunkSize {
                            received += Int64(buffer.count)
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    received += Int64(buffer.count)
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    guard received == length - offset else { throw MediaDataError.outOfRange }
                    continuation.finish()
                } catch let error as TransportError {
                    continuation.finish(throwing: TransportMediaDataProvider.map(error))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
