import Foundation
import HTTPTypes
import OpenAPIRuntime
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

    /// `profile` is omitted for the original file, which the server serves through the module's own handler.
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

// MARK: Streams for AVPlayer

extension Transport: RemoteStreamOpening {
    /// Chooses how AVPlayer reads a server stream (`docs/transcoding.md`, streaming semantics):
    /// originals and cached representations are ordinary seekable HTTP through a capability
    /// URL; an uncached transcode is a live encode that AVPlayer reads as it arrives, opened at
    /// `start` (`?t=`) because a live stream has no byte ranges. A `HEAD` decides without
    /// starting an encoder.
    func open(_ ref: MediaRef, profile: AudioProfile, at start: TimeInterval) async throws -> RemoteStream {
        let path = MediaRoute.path(for: ref)
        let query = MediaRoute.query(for: profile)
        guard profile != .original else {
            return RemoteStream(url: try await capabilityURL(path: path, query: query), isLive: false, startTime: 0)
        }
        let head: Response
        do {
            head = try await send(Request("HEAD", path, query: query))
        } catch let error as TransportError {
            throw TransportMediaDataProvider.map(error)
        }
        if head.header("X-Neptone-Representation-State") == "cached" {
            return RemoteStream(url: try await capabilityURL(path: path, query: query), isLive: false, startTime: 0)
        }
        let duration = head.header("X-Neptone-Duration-MS").flatMap(Double.init).map { $0 / 1000 }
        var start = max(0, start)
        if let duration, start >= duration { start = max(0, duration - 1) }
        let liveQuery = start >= 0.001 ? query + [URLQueryItem(name: "t", value: String(format: "%.3f", start))] : query
        let url = try await capabilityURL(path: path, query: liveQuery)
        var components = URLComponents()
        components.path = path
        components.queryItems = liveQuery
        let remaining = max(1, (duration ?? 3_600) - start)
        return RemoteStream(url: url, isLive: true, startTime: start >= 0.001 ? (start * 1000).rounded() / 1000 : 0,
                            liveSource: LiveByteSource(http: self, path: components.string ?? path, remainingSeconds: remaining))
    }
}

/// A live transcode as a `ByteSource` for AVPlayer's resource loader: one streamed GET whose
/// bytes are kept as they arrive and served by range. The length is an upper estimate
/// (the remaining duration at 320 kbps); reads past the real end come back short, which ends
/// the asset.
actor LiveByteSource: ByteSource {
    static let bytesPerSecondEstimate = 40_000.0

    private let http: any AuthenticatedHTTP
    private let path: String
    private let estimatedLength: Int64
    private var buffer = Data()
    private var info: MediaContentInfo?
    private var finished = false
    private var failure: (any Error)?
    private var pump: Task<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(http: any AuthenticatedHTTP, path: String, remainingSeconds: TimeInterval) {
        self.http = http
        self.path = path
        estimatedLength = Int64(remainingSeconds * Self.bytesPerSecondEstimate) + 1_000_000
    }

    deinit { pump?.cancel() }

    func contentInfo() async throws -> MediaContentInfo {
        startIfNeeded()
        while info == nil, failure == nil { await waitForChange() }
        if let info { return info }
        throw failure!
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        startIfNeeded()
        while Int64(buffer.count) < range.upperBound, !finished, failure == nil {
            try Task.checkCancellation()
            await waitForChange()
        }
        let lower = Int(min(range.lowerBound, Int64(buffer.count)))
        let upper = Int(min(range.upperBound, Int64(buffer.count)))
        if lower == upper, let failure { throw failure }
        return buffer.subdata(in: lower..<upper)
    }

    private func startIfNeeded() {
        guard pump == nil else { return }
        let http = http
        let path = path
        pump = Task { [weak self] in
            do {
                let result = try await http.send(HTTPRequest(method: .get, scheme: nil, authority: nil, path: path), body: nil)
                guard result.response.status.code == 200 else {
                    throw MediaDataError.transport("live stream refused: HTTP \(result.response.status.code)")
                }
                let mime = result.response.headerFields[.contentType]
                await self?.started(MediaContentInfo(length: self?.estimatedLength ?? 0, contentType: MediaRoute.contentType(mime)))
                if let body = result.body {
                    for try await chunk in body {
                        guard let self else { return }
                        await self.append(Data(chunk))
                    }
                }
                await self?.finish(nil)
            } catch {
                await self?.finish(error)
            }
        }
    }

    private func started(_ info: MediaContentInfo) { self.info = info; wakeAll() }
    private func append(_ data: Data) { buffer.append(data); wakeAll() }
    private func finish(_ error: (any Error)?) {
        finished = true
        if let error, !(error is CancellationError) { failure = error }
        wakeAll()
    }

    private func waitForChange() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    private func wakeAll() {
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
