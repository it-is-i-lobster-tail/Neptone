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
        case .failed: "MediaVault couldn't prepare this download."
        case .stale: "This item changed on the server. Download it again."
        case .multiFileBook: "This book has several files. Download it again from its page."
        case .notReady: "MediaVault is still preparing this download."
        case .rejected: "MediaVault refused this download."
        }
    }
}

/// Download paths carry opaque IDs. Give the loopback proxy the media kind
/// per request, including generated-client calls. It strips this header before TLS.
private struct DownloadHTTP: AuthenticatedHTTP {
    let base: any AuthenticatedHTTP
    let kind: MediaKind

    func send(_ request: HTTPRequest, body: HTTPBody?) async throws -> AuthenticatedHTTPResponse {
        var request = request
        request.headerFields[HTTPField.Name("X-Neptone-Download-Module")!] = kind.rawValue
        return try await base.send(request, body: body)
    }
}

private extension DownloadGroup {
    var mediaKind: MediaKind {
        switch kind {
        case .book: .audiobooks
        case .album, .playlist: .music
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

    private let http: any AuthenticatedHTTP
    private let rangeSize: Int64
    private let pollSeconds: Int
    private let maxPolls: Int
    private var jobs: [MediaRef: Job] = [:]
    private var downloadIDs: [String: String] = [:]

    init(http: any AuthenticatedHTTP, rangeSize: Int64 = 1_024 * 1_024, pollSeconds: Int = 25, maxPolls: Int = 120) {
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
        try await contentInfo(for: ref, group: nil, profile: profile)
    }

    func contentInfo(for ref: MediaRef, group: DownloadGroup?, profile: AudioProfile) async throws -> MediaContentInfo {
        var job: Job
        do {
            job = try await prepare(ref, group: group, profile: profile)
        } catch ServerDownloadError.stale {
            // The source changed or access came back: drop the old request and ask once more.
            if let group { await release(group: group) } else { await release(ref) }
            job = try await prepare(ref, group: group, profile: profile)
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
                        let data = try await self.read(job, kind: ref.kind, range: position ..< end)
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
        await confirm(ref, group: nil, profile: profile, digest: digest)
    }

    /// Confirms one file. Files of a group are confirmed one by one as each verifies; a file
    /// kept from an older playlist snapshot is confirmed into the new one without fetching.
    func confirm(_ ref: MediaRef, group: DownloadGroup?, profile: AudioProfile, digest: String) async {
        var job = jobs[ref]
        if job == nil || (group != nil && job.map { downloadIDs[Self.key(ref, group: group)] != $0.downloadID } == true) {
            job = try? await prepare(ref, group: group, profile: profile)
        }
        // Domain digests are `sha256:<hex>`; the server wants the bare hex.
        guard let job, digest.lowercased() == "sha256:" + job.sha256 else { return }
        let api = NeptoneAPI(http: DownloadHTTP(base: http, kind: ref.kind))
        let body = Schemas.DownloadConfirmation(files: [.init(fileId: job.fileID, sha256: job.sha256)])
        _ = try? await api.call { client in
            try await client.confirmDownload(path: .init(id: job.downloadID), headers: .init(idempotencyKey: NeptoneAPI.newIdempotencyKey()), body: .json(body))
        }
    }

    func release(_ ref: MediaRef) async {
        await releaseAll(refs: [ref], groups: [])
    }

    /// Deletes the group's current server download (found by kind and item if this run never
    /// made it). Only that one: a playlist's newer snapshot shares its kind and item.
    func release(group: DownloadGroup) async {
        let key = Self.key(MediaRef(.music, ""), group: group)
        var found = downloadIDs.removeValue(forKey: key)
        if found == nil {
            found = await serverDownloads().first { Self.keys(kind: $0.kind, item: $0.itemId).contains(key) }?.id
        }
        guard let id = found else { return }
        jobs = jobs.filter { $0.value.downloadID != id }
        await delete(id, kind: group.mediaKind)
    }

    /// Deletes every server download of these items and groups, whatever its profile or
    /// snapshot, with one listing of this device's downloads for the lot (Remove All, and
    /// removing an item).
    func releaseAll(refs: [MediaRef], groups: [DownloadGroup]) async {
        guard !refs.isEmpty || !groups.isEmpty else { return }
        var targets = [String: MediaKind]()
        var ids = [String: MediaKind]()
        for ref in refs {
            let key = Self.key(ref, group: nil)
            targets[key] = ref.kind
            if let id = jobs.removeValue(forKey: ref)?.downloadID { ids[id] = ref.kind }
            if let id = downloadIDs.removeValue(forKey: key) { ids[id] = ref.kind }
        }
        for group in groups {
            let key = Self.key(MediaRef(.music, ""), group: group)
            targets[key] = group.mediaKind
            if let id = downloadIDs.removeValue(forKey: key) { ids[id] = group.mediaKind }
        }
        // Earlier runs, and the same item at another profile, made downloads this run never saw.
        for summary in await serverDownloads() {
            for key in Self.keys(kind: summary.kind, item: summary.itemId) {
                if let kind = targets[key] { ids[summary.id] = kind }
            }
        }
        jobs = jobs.filter { ids[$0.value.downloadID] == nil }
        for (id, kind) in ids { await delete(id, kind: kind) }
    }

    /// Every download of this device, all pages.
    private func serverDownloads() async -> [Schemas.DownloadSummary] {
        let api = NeptoneAPI(http: http)
        var all: [Schemas.DownloadSummary] = []
        var cursor: String?
        repeat {
            let page = cursor
            guard let (output, _) = try? await api.call({ client in try await client.listDownloads(query: .init(cursor: page, limit: 100)) }),
                  case .ok(let ok) = output, let list = try? ok.body.json else { break }
            all += list.downloads
            cursor = list.nextCursor.isEmpty ? nil : list.nextCursor
        } while cursor != nil
        return all
    }

    /// The keys (`key(_:group:)`) a server download of this kind and item can be held under.
    private static func keys(kind: Schemas.DownloadKind, item: String) -> [String] {
        switch kind {
        case .musicTrack: ["\(MediaKind.music.rawValue):\(item)"]
        case .episode: ["\(MediaKind.podcasts.rawValue):\(item)"]
        // A single-file book is fetched on its own; a multi-file one as a group.
        case .book: ["\(MediaKind.audiobooks.rawValue):\(item)", "\(DownloadGroup.Kind.book.rawValue):\(item)"]
        case .album: ["\(DownloadGroup.Kind.album.rawValue):\(item)"]
        case .playlist: ["\(DownloadGroup.Kind.playlist.rawValue):\(item)"]
        case ._unknown: []
        }
    }

    private func delete(_ id: String, kind: MediaKind) async {
        let api = NeptoneAPI(http: DownloadHTTP(base: http, kind: kind))
        _ = try? await api.call { client in
            try await client.deleteDownload(path: .init(id: id), headers: .init(idempotencyKey: NeptoneAPI.newIdempotencyKey()))
        }
    }

    private func job(_ ref: MediaRef) -> Job? { jobs[ref] }

    static func kind(_ group: DownloadGroup) -> Schemas.DownloadKind {
        switch group.kind {
        case .book: .book
        case .album: .album
        case .playlist: .playlist
        }
    }

    /// The server download an item's file comes from: its group's, or its own.
    private static func key(_ ref: MediaRef, group: DownloadGroup?) -> String {
        group.map { "\($0.kind.rawValue):\($0.id)" } ?? "\(ref.kind.rawValue):\(ref.id)"
    }

    private func prepare(_ ref: MediaRef, group: DownloadGroup?, profile: AudioProfile) async throws -> Job {
        let api = NeptoneAPI(http: DownloadHTTP(base: http, kind: ref.kind))
        let item = Schemas.DownloadItemRequest(kind: group.map(Self.kind) ?? Self.kind(ref), id: group?.id ?? ref.id, profile: Self.profile(profile))
        let request = Schemas.DownloadRequest(items: [item])
        let (output, capture) = try await api.call { client in
            try await client.createDownloads(headers: .init(idempotencyKey: NeptoneAPI.newIdempotencyKey()), body: .json(request))
        }
        guard case .created(let created) = output, var download = try created.body.json.downloads.first else {
            if [400, 409, 422].contains(capture.status) { throw ServerDownloadError.rejected(capture.status) }
            throw NeptoneAPI.failure(capture)
        }
        downloadIDs[Self.key(ref, group: group)] = download.id
        let fileItem = group == nil ? nil : ref.id
        var polls = 0
        while true {
            if let job = try Self.job(from: download, item: fileItem) { return job }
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

    /// The ready file, nil while it's still being prepared. `item` picks one file of a
    /// group download (a book track, an album or playlist track); each file is fetched as
    /// soon as it's ready, without waiting for the rest.
    static func job(from download: Schemas.Download, item: String? = nil) throws -> Job? {
        switch download.state {
        case .stale: throw ServerDownloadError.stale
        case .failed where item == nil: throw ServerDownloadError.failed(download.failureCode?.rawValue)
        case .failed, .queued, .transcoding, .ready, ._unknown: break
        }
        let file: Schemas.DownloadFile
        if let item {
            guard let match = download.files.first(where: { $0.itemId == item }) else {
                // Not in this snapshot (the playlist changed): ask for a fresh one.
                if download.files.count == download.filesTotal { throw ServerDownloadError.stale }
                return nil
            }
            file = match
        } else {
            guard download.filesTotal <= 1 else { throw ServerDownloadError.multiFileBook }
            guard let first = download.files.first else { return nil }
            file = first
        }
        switch file.state {
        case .failed: throw ServerDownloadError.failed(file.failureCode?.rawValue)
        case .stale: throw ServerDownloadError.stale
        case .queued, .transcoding, ._unknown: return nil
        case .ready:
            guard let sha = file.sha256, let bytes = file.bytes, bytes > 0 else { return nil }
            return Job(downloadID: download.id, fileID: file.fileId, revision: download.revision, sha256: sha, bytes: bytes, mimeType: file.mimeType)
        }
    }

    /// One byte range, only if the file is still the one we started (`If-Range` on the
    /// SHA-256 ETag: a changed file comes back whole with 200, which means stale).
    private func read(_ job: Job, kind: MediaKind, range: Range<Int64>) async throws -> Data {
        var request = HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/v1/me/downloads/\(job.downloadID)/files/\(job.fileID)")
        request.headerFields[.range] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
        request.headerFields[.ifRange] = "\"\(job.sha256)\""
        let response = try await sendRange(request, kind: kind)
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
        default:
            let body = (try? await Self.collect(response.body, limit: 16_384)) ?? Data()
            let problem = APIProblem(status: response.response.status.code, body: body, headers: response.response.headerFields)
            throw NeptoneAPI.error(for: problem)
        }
    }

    /// A different replica can still be preparing a ready job's file. Retry
    /// only that range with the original If-Range validator and module hint.
    private func sendRange(_ request: HTTPRequest, kind: MediaKind) async throws -> AuthenticatedHTTPResponse {
        let transport = DownloadHTTP(base: http, kind: kind)
        var retries = 0
        while true {
            try Task.checkCancellation()
            let result = try await transport.send(request, body: nil)
            guard result.response.status.code == 409 else { return result }
            let body = (try? await Self.collect(result.body, limit: 16_384)) ?? Data()
            let problem = APIProblem(status: 409, body: body, headers: result.response.headerFields)
            if problem.code == "media_revision_changed" { throw ServerDownloadError.stale }
            guard problem.code == "download_not_ready", retries < maxPolls,
                  let delay = problem.retryAfter, (0...30).contains(delay) else {
                throw ServerDownloadError.notReady
            }
            retries += 1
            try await Task.sleep(for: .seconds(max(1, delay)))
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
