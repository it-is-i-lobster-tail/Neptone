import Foundation
import HTTPTypes
import OpenAPIRuntime
import UniformTypeIdentifiers

enum ServerDownloadError: Error, Hashable, Sendable {
    case failed(String?)
    case stale
    case multiFileBook
    case notReady
    case rejected(Int)

    var reason: String {
        switch self {
        case .failed: "NeptoneD couldn't prepare this download."
        case .stale: "This item changed on the server. Download it again."
        case .multiFileBook: "Books with several files can't be downloaded yet."
        case .notReady: "NeptoneD is still preparing this download."
        case .rejected: "NeptoneD refused this download."
        }
    }
}

/// Downloads prepared by the server (`/v1/me/downloads`): request the item at a profile,
/// long-poll until its file is ready, fetch it in byte ranges validated against its SHA-256
/// ETag, and confirm once the stored copy verifies. Only ready files are fetched, so a live
/// transcode is never stored.
actor ServerDownloadFetcher: DownloadFetcher {
    struct Job: Hashable, Sendable {
        var downloadID: String
        var fileID: String
        var revision: String
        var sha256: String
        var bytes: Int64
        var mimeType: String
    }

    private let api: NeptoneAPI
    private let http: any AuthenticatedHTTP
    private let rangeSize: Int64
    private let pollSeconds: Int
    private let maxPolls: Int
    private var jobs: [MediaRef: Job] = [:]
    private var downloadIDs: [MediaRef: String] = [:]

    init(http: any AuthenticatedHTTP, rangeSize: Int64 = 1_024 * 1_024, pollSeconds: Int = 25, maxPolls: Int = 120) {
        api = NeptoneAPI(http: http)
        self.http = http
        self.rangeSize = rangeSize
        self.pollSeconds = pollSeconds
        self.maxPolls = maxPolls
    }

    static func kind(_ ref: MediaRef) -> Schemas.DownloadKind {
        switch ref.kind {
        case .music: .musicTrack
        case .podcasts: .episode
        case .audiobooks: .book
        }
    }

    static func profile(_ profile: AudioProfile) -> Schemas.Profile {
        Schemas.Profile(rawValue: profile.rawValue) ?? .original
    }

    func contentInfo(for ref: MediaRef, profile: AudioProfile) async throws -> MediaContentInfo {
        var job: Job
        do {
            job = try await prepare(ref, profile: profile)
        } catch ServerDownloadError.stale {
            // The source changed or access came back: drop the old request and ask once more.
            await release(ref)
            job = try await prepare(ref, profile: profile)
        }
        jobs[ref] = job
        return MediaContentInfo(
            length: job.bytes,
            contentType: Self.contentType(job.mimeType),
            digest: "sha256:" + job.sha256,
            isByteRangeAccessSupported: true
        )
    }

    nonisolated func bytes(for ref: MediaRef, profile: AudioProfile, from offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let job = await self.job(ref) else { throw ServerDownloadError.notReady }
                    var position = offset
                    while position < length {
                        try Task.checkCancellation()
                        let end = min(position + self.rangeSize, length)
                        let data = try await self.read(job, range: position ..< end)
                        continuation.yield(data)
                        position = end
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func confirm(_ ref: MediaRef, profile: AudioProfile, digest: String) async {
        // Domain digests are `sha256:<hex>`; the server wants the bare hex.
        guard let job = jobs[ref], digest.lowercased() == "sha256:" + job.sha256 else { return }
        let body = Schemas.DownloadConfirmation(files: [.init(fileId: job.fileID, sha256: job.sha256)])
        _ = try? await api.call { client in
            try await client.confirmDownload(path: .init(id: job.downloadID), headers: .init(idempotencyKey: NeptoneAPI.newIdempotencyKey()), body: .json(body))
        }
    }

    func release(_ ref: MediaRef) async {
        let id = jobs.removeValue(forKey: ref)?.downloadID ?? downloadIDs.removeValue(forKey: ref)
        guard let id else { return }
        downloadIDs[ref] = nil
        _ = try? await api.call { client in
            try await client.deleteDownload(path: .init(id: id), headers: .init(idempotencyKey: NeptoneAPI.newIdempotencyKey()))
        }
    }

    private func job(_ ref: MediaRef) -> Job? { jobs[ref] }

    private func prepare(_ ref: MediaRef, profile: AudioProfile) async throws -> Job {
        let request = Schemas.DownloadRequest(items: [.init(kind: Self.kind(ref), id: ref.id, profile: Self.profile(profile))])
        let (output, capture) = try await api.call { client in
            try await client.createDownloads(headers: .init(idempotencyKey: NeptoneAPI.newIdempotencyKey()), body: .json(request))
        }
        guard case .created(let created) = output, var download = try created.body.json.downloads.first else {
            if [400, 409, 422].contains(capture.status) { throw ServerDownloadError.rejected(capture.status) }
            throw NeptoneAPI.failure(capture)
        }
        downloadIDs[ref] = download.id
        var polls = 0
        while true {
            if let job = try Self.job(from: download) { return job }
            polls += 1
            guard polls <= maxPolls else { throw ServerDownloadError.notReady }
            try Task.checkCancellation()
            let current = download
            let wait = pollSeconds
            let (output, capture) = try await api.call { client in
                try await client.getDownload(
                    path: .init(id: current.id),
                    query: .init(wait: wait),
                    headers: .init(ifNoneMatch: "\"\(current.revision)\"")
                )
            }
            switch output {
            case .ok(let ok): download = try ok.body.json
            case .notModified: continue
            default:
                if capture.status == 404 { throw ServerDownloadError.stale }
                throw NeptoneAPI.failure(capture)
            }
        }
    }

    /// The ready file, nil while it's still being prepared.
    static func job(from download: Schemas.Download) throws -> Job? {
        switch download.state {
        case .failed: throw ServerDownloadError.failed(download.failureCode)
        case .stale: throw ServerDownloadError.stale
        case .queued, .transcoding, .ready, ._unknown: break
        }
        guard download.filesTotal <= 1 else { throw ServerDownloadError.multiFileBook }
        guard let file = download.files.first else { return nil }
        switch file.state {
        case .failed: throw ServerDownloadError.failed(file.failureCode)
        case .stale: throw ServerDownloadError.stale
        case .queued, .transcoding, ._unknown: return nil
        case .ready:
            guard let sha = file.sha256, let bytes = file.bytes, bytes > 0 else { return nil }
            return Job(downloadID: download.id, fileID: file.fileId, revision: download.revision, sha256: sha, bytes: bytes, mimeType: file.mimeType)
        }
    }

    /// One byte range, only if the file is still the one we started (`If-Range` on the
    /// SHA-256 ETag: a changed file comes back whole with 200, which means stale).
    private func read(_ job: Job, range: Range<Int64>) async throws -> Data {
        var request = HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/v1/me/downloads/\(job.downloadID)/files/\(job.fileID)")
        request.headerFields[.range] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
        request.headerFields[.ifRange] = "\"\(job.sha256)\""
        let response = try await http.send(request, body: nil)
        switch response.response.status.code {
        case 206:
            let data = try await Self.collect(response.body, limit: Int(range.count))
            guard data.count == range.count else { throw MediaDataError.outOfRange }
            return data
        case 200:
            // A one-range request covering the whole file is answered 200 by some servers.
            if range.lowerBound == 0, range.upperBound == job.bytes {
                return try await Self.collect(response.body, limit: Int(job.bytes))
            }
            throw ServerDownloadError.stale
        case 404, 410, 412:
            throw ServerDownloadError.stale
        case 409:
            throw ServerDownloadError.notReady
        default:
            let body = (try? await Self.collect(response.body, limit: 16_384)) ?? Data()
            let problem = APIProblem(status: response.response.status.code, body: body, headers: response.response.headerFields)
            throw NeptoneAPI.error(for: problem)
        }
    }

    private static func collect(_ body: HTTPBody?, limit: Int) async throws -> Data {
        guard let body else { return Data() }
        return try await Data(collecting: body, upTo: max(limit, 1))
    }

    static func contentType(_ mime: String) -> String {
        let base = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? mime
        switch base {
        case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac", "audio/m4b": return UTType.mpeg4Audio.identifier
        case "audio/mpeg", "audio/mp3": return UTType.mp3.identifier
        default: return UTType(mimeType: base)?.identifier ?? UTType.audio.identifier
        }
    }
}
