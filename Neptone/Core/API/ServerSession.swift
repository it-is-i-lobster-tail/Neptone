import Foundation
import GRDB

/// Keeps the store in step with the server while the app runs: refreshes the account from
/// `/v1/me`, pushes and pulls through `SyncEngine`, and queues new episodes of followed shows
/// when auto-download is on. Account problems (revoked, disabled, expired certificate) go to
/// the account repository, which the UI follows.
actor ServerSession {
    private let accountAPI: AccountAPI
    private let database: AppDatabase
    private let account: any AccountRepository
    private let downloads: DownloadManager?
    private let interval: Duration
    private let engine: SyncEngine?
    private var wake: AsyncStream<Wake>.Continuation?
    /// Unsent outbox entries already handed to a push (or present at launch). Sequence numbers
    /// restart once the outbox empties, so entries are told apart by id.
    private var flushedIDs: Set<UUID> = []
    private let flushDelay: Duration

    private enum Wake { case refresh, flush, retry }
    private var retryRequested = false
    private let retryDelays: [Duration]
    private(set) var lastError: RemoteAPIError?

    init(http: any AuthenticatedHTTP, database: AppDatabase, account: any AccountRepository, downloads: DownloadManager?, engine: SyncEngine?, interval: Duration = .seconds(900), flushDelay: Duration = .milliseconds(300),
         retryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(120)]) {
        self.retryDelays = retryDelays
        self.flushDelay = flushDelay
        accountAPI = AccountAPI(http: http)
        self.engine = engine
        self.database = database
        self.account = account
        self.downloads = downloads
        self.interval = interval
    }

    /// Asks the running loop for a refresh now (foreground, pull-to-refresh, local edits).
    nonisolated func requestRefresh() {
        Task { await self.signal() }
    }

    private func signal() { wake?.yield(.refresh) }

    /// Refreshes on start, on request, and every `interval` until cancelled. A new local
    /// change (mark played, follow, a playlist edit…) is pushed right away instead of waiting
    /// for the next refresh.
    func run() async {
        let (stream, continuation) = AsyncStream.makeStream(of: Wake.self, bufferingPolicy: .bufferingNewest(8))
        wake = continuation
        flushedIDs = unsentIDs()
        let interval = interval
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                continuation.yield(.refresh)
            }
        }
        let outbox = database.changes(tracking: ["outbox"])
        let flushDelay = flushDelay
        let watcher = Task { [weak self] in
            for await _ in outbox {
                // Let a burst of edits land, then push them together.
                try? await Task.sleep(for: flushDelay)
                await self?.flushIfNewChanges()
            }
        }
        var retry: Task<Void, Never>?
        var attempt = 0
        defer {
            ticker.cancel()
            watcher.cancel()
            retry?.cancel()
            wake = nil
        }
        continuation.yield(.refresh)
        for await reason in stream {
            if Task.isCancelled { break }
            switch reason {
            case .refresh: await refresh()
            case .flush: await flush()
            case .retry:
                guard retryRequested else { continue }
                await refresh()
            }
            retry?.cancel()
            guard retryRequested else {
                attempt = 0
                continue
            }
            // A bounded burst, then rely on the periodic or explicit refresh.
            // Never schedule a retry for a revoked or disabled account.
            guard attempt < retryDelays.count else { continue }
            let delay = retryDelays[attempt]
            attempt += 1
            retry = Task {
                do { try await Task.sleep(for: delay) } catch { return }
                continuation.yield(.retry)
            }
        }
    }

    /// Only entries newer than the last push trigger one: a push that fails keeps its entries
    /// (and updates them), which must not trigger another.
    private func flushIfNewChanges() {
        let unsent = unsentIDs()
        guard !unsent.isSubset(of: flushedIDs) else { return }
        flushedIDs = unsent
        wake?.yield(.flush)
    }

    private func unsentIDs() -> Set<UUID> {
        let ids = try? database.writer.read { db in
            try OutboxEntry.filter(Column("state") == OutboxState.pending.rawValue && Column("attempts") == 0).fetchAll(db).map(\.id)
        }
        return Set(ids ?? [])
    }

    /// Sends the outbox now (no pull: the next refresh brings other devices' changes).
    private func flush() async {
        retryRequested = false
        guard let engine, case .signedIn = await account.state() else { return }
        flushedIDs.formUnion(unsentIDs())
        let report = await engine.push()
        retryRequested = report.shouldRetry
        if let error = report.stoppedOnTransientError { lastError = .transient(error) }
    }

    /// One full round: account, then sync, then auto-downloads.
    @discardableResult
    func refresh() async -> Bool {
        retryRequested = false
        // A disabled account keeps asking, so re-enabling it on the server takes effect.
        switch await account.state() {
        case .signedIn, .disabled: break
        default: return false
        }
        do {
            let me = try await accountAPI.me()
            await account.update(from: me.account)
            let result = try await engine?.sync()
            if let message = result?.push.stoppedOnTransientError {
                // A successful pull proves connectivity only.
                noteReachability(failure: nil)
                retryRequested = result?.push.shouldRetry == true
                lastError = .transient(message)
                return false
            }
            await queueNewEpisodes()
            await refreshPlaylistDownloads()
            lastError = nil
            noteReachability(failure: nil)
            return true
        } catch let error as RemoteAPIError {
            lastError = error
            if case .transient(let message) = error {
                retryRequested = true
                noteReachability(failure: message)
            }
            await Self.route(error, to: account)
            return false
        } catch {
            lastError = .transient(String(describing: error))
            noteReachability(failure: String(describing: error))
            return false
        }
    }

    /// For Settings › Sync and the library's status line: when the server was last reached.
    private func noteReachability(failure: String?) {
        let now = Date()
        let previous = try? database.codable(ServerReachability.self, for: .serverReachability)
        let next = ServerReachability(lastAttempt: now, lastSuccess: failure == nil ? now : previous?.lastSuccess, failure: failure)
        try? database.setCodable(next, for: .serverReachability)
    }

    static func route(_ error: RemoteAPIError, to account: any AccountRepository) async {
        switch error {
        case .deviceRevoked: await account.markRevoked()
        case .accountDisabled: await account.markDisabled()
        case .reenrollRequired: await account.markNeedsReenrollment()
        default: break
        }
    }

    /// A downloaded playlist is a server snapshot: when the playlist's revision moved on,
    /// ask for the new snapshot (see `DownloadManager.refreshPlaylist`).
    private func refreshPlaylistDownloads() async {
        guard let downloads else { return }
        let grouped = Set(await downloads.downloads().compactMap { $0.group?.kind == .playlist ? $0.group : nil })
        guard !grouped.isEmpty else { return }
        let playlists: [(Playlist, [Track])] = (try? await database.writer.read { db in
            try grouped.compactMap { group -> (Playlist, [Track])? in
                guard let playlist = try Playlist.fetchOne(db, key: group.id), playlist.revision != group.revision else { return nil }
                let tracks = try Track.fetchAll(db, keys: playlist.trackIDs)
                let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                return (playlist, playlist.trackIDs.compactMap { byID[$0] })
            }
        }) ?? []
        for (playlist, tracks) in playlists {
            let requests = tracks.map { DownloadRequest(ref: $0.ref, title: $0.title, audioVersion: $0.audioVersion, expectedDigest: nil) }
            await downloads.refreshPlaylist(playlist, tracks: requests)
        }
    }

    /// New, unplayed episodes of followed shows, when the listener turned auto-download on.
    private func queueNewEpisodes() async {
        guard let downloads else { return }
        let settings = await downloads.settings()
        guard settings.autoDownloadNewEpisodes else { return }
        let since = (try? database.codable(Date.self, for: .autoDownloadCheckpoint)) ?? Date().addingTimeInterval(-7 * 86_400)
        let episodes: [Episode] = (try? await database.writer.read { db in
            let followed = Set(try Show.fetchAll(db).filter(\.isFollowed).map(\.id))
            return try Episode.fetchAll(db).filter { followed.contains($0.showID) && settings.autoDownloads(show: $0.showID) && $0.isNew && $0.isAvailable && TimeInterval($0.publishedOrder) > since.timeIntervalSince1970 }
        }) ?? []
        let existing = Set(await downloads.downloads().map(\.ref))
        let requests = episodes
            .filter { !existing.contains(MediaRef(.podcasts, $0.id)) }
            .map { DownloadRequest(ref: MediaRef(.podcasts, $0.id), title: $0.title, audioVersion: $0.audioVersion, expectedDigest: nil) }
        await downloads.enqueue(requests)
        try? database.setCodable(Date(), for: .autoDownloadCheckpoint)
    }
}
