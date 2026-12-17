import Foundation
import GRDB

/// Downloads media for offline listening and stores it encrypted at rest.
///
/// * The queue lives in the `download` table, so it survives relaunches; anything that was in
///   flight when the app stopped resumes from the last complete encrypted chunk.
/// * Bytes come from a `DownloadFetcher` (normally the same `MediaDataProvider` the player
///   streams from) and are written with `EncryptedFileWriter` under a per-file key wrapped by
///   the Keychain master key. Plaintext never touches the disk.
/// * Every finished file is checked against the server's SHA-256; a mismatch deletes the file
///   and fetches it again, up to `maxVerificationAttempts` times.
/// * Each kind's "Download over Cellular" choice, the storage cap and the free-space reserve
///   hold items in `waitingForWiFi` / `waitingForStorage` until conditions change; on
///   cellular only the kinds that are Wi-Fi only wait (and pause if already downloading).
/// * A finished download stays playable for as long as it is kept: there is no offline time
///   limit. Files are erased when the device is signed out, revoked or its account disabled
///   (seen while the server is reachable), and when the server deletes or withdraws an item
///   (`purge`).
actor DownloadManager: DownloadsRepository {
    static let maxConcurrent = 2
    static let maxVerificationAttempts = 3
    /// Free space always left for the system and other apps.
    static let freeSpaceReserve: Int64 = 512 * 1_024 * 1_024

    let database: AppDatabase
    let directory: URL
    private let fetcher: any DownloadFetcher
    private let keyring: DownloadKeyring
    private let network: any NetworkMonitoring
    private let storage: any StorageInspecting
    private let clock: any WallClock
    private let syncInterval: Int64
    private let broadcaster = Broadcaster<Void>()

    private var tasks: [MediaRef: Task<Void, Never>] = [:]
    private var networkObservation: Task<Void, Never>?
    private var started = false

    init(
        database: AppDatabase,
        directory: URL,
        fetcher: any DownloadFetcher,
        keyring: DownloadKeyring,
        network: any NetworkMonitoring,
        storage: (any StorageInspecting)? = nil,
        clock: any WallClock = SystemWallClock(),
        syncInterval: Int64 = 1_024 * 1_024
    ) {
        self.database = database
        self.directory = directory
        self.fetcher = fetcher
        self.keyring = keyring
        self.network = network
        self.storage = storage ?? SystemStorageInspector(directory: directory)
        self.clock = clock
        self.syncInterval = syncInterval
    }

    /// Recovers the persisted queue and starts work. Safe to call more than once.
    func start() {
        guard !started else { return }
        started = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var excluded = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)

        for var record in allRecords() where record.state == .downloading || record.state == .verifying {
            record.state = .queued
            save(record)
        }
        removeOrphanedFiles()
        if !keyring.hasMasterKey() {
            // The Keychain lost the master key (reset, restore to another device…): whatever
            // is on disk can never be decrypted again.
            for record in allRecords() where record.partCount == 0 && (record.receivedBytes > 0 || record.state == .completed) {
                markUnreadable(record)
            }
        }
        let updates = network.updates()
        networkObservation = Task { [weak self] in
            for await _ in updates { await self?.networkChanged() }
        }
        schedule()
    }

    /// Waits until no download is running (tests).
    func waitUntilIdle() async {
        while let task = tasks.values.first {
            await task.value
        }
    }

    // MARK: DownloadsRepository

    /// Everything the listener asked for; a multi-file book is one record (its parts are not listed).
    func downloads() -> [DownloadRecord] { allRecords().filter { !$0.isBookPart } }
    nonisolated func updates() -> AsyncStream<Void> { broadcaster.stream() }

    func enqueue(_ request: DownloadRequest) throws {
        let publicPodcast = request.publicPodcast
        guard request.ref.isPublicPodcast == (publicPodcast != nil) else { throw URLError(.badURL) }
        if let publicPodcast {
            guard publicPodcast.id == request.ref, request.group == nil, request.parts.isEmpty else {
                throw URLError(.badURL)
            }
        }
        start()
        if let existing = record(request.ref) {
            guard existing.audioVersion != request.audioVersion || existing.partCount != request.parts.count else {
                if var updated = record(request.ref), request.group != nil, updated.group != request.group, !updated.isBookPart {
                    // Same file, now (also) part of a newer album or playlist download.
                    updated.group = request.group
                    save(updated)
                }
                if existing.state == .failed || existing.state == .paused { resume(request.ref) }
                return
            }
            // A new version on the server replaces the old download.
            remove(existing)
        }
        let settings = settings()
        let status = network.current()
        let now = clock.now()
        // Shown while queued; the transfer resolves it again for the network it starts on.
        let profile = publicPodcast != nil ? AudioProfile.original : Self.profile(for: request.ref.kind, settings: settings, status: status)
        func newRecord(_ ref: MediaRef, audioVersion: AudioVersion, group: DownloadGroup?, partCount: Int = 0) -> DownloadRecord {
            DownloadRecord(
                ref: ref, title: request.title, profile: profile,
                state: .queued, audioVersion: audioVersion, expectedDigest: partCount > 0 ? nil : request.expectedDigest,
                totalBytes: nil, receivedBytes: 0, contentType: nil,
                fileName: partCount > 0 ? "" : UUID().uuidString.lowercased() + ".npte",
                attempts: 0, failureReason: nil, createdAt: now, updatedAt: now, group: group, partCount: partCount,
                publicPodcast: publicPodcast
            )
        }
        if request.parts.isEmpty {
            save(newRecord(request.ref, audioVersion: request.audioVersion, group: request.group))
        } else {
            let group = DownloadGroup(kind: .book, id: request.ref.id)
            for part in request.parts {
                let ref = MediaRef(request.ref.kind, part.id)
                if let stale = record(ref) { remove(stale) }
                save(newRecord(ref, audioVersion: part.audioVersion, group: group), mirror: false)
            }
            save(newRecord(request.ref, audioVersion: request.audioVersion, group: group, partCount: request.parts.count))
        }
        schedule()
    }

    func pause(_ ref: MediaRef) {
        if let book = record(ref), book.partCount > 0 {
            parts(of: book).forEach { pause($0.ref) }
            return
        }
        guard var record = record(ref), record.state != .completed else { return }
        tasks.removeValue(forKey: ref)?.cancel()
        record.state = .paused
        save(record)
        schedule()
    }

    func resume(_ ref: MediaRef) {
        if let book = record(ref), book.partCount > 0 {
            parts(of: book).forEach { resume($0.ref) }
            return
        }
        guard var record = record(ref), [.paused, .failed, .waitingForStorage, .waitingForWiFi].contains(record.state) else { return }
        record.state = .queued
        record.failureReason = nil
        if record.attempts >= Self.maxVerificationAttempts { record.attempts = 0 }
        save(record)
        schedule()
    }

    func cancel(_ ref: MediaRef) {
        guard let record = record(ref) else { return }
        remove(record)
        schedule(retryStorage: true)
        guard !ref.isPublicPodcast else { return }
        let fetcher = fetcher
        if record.partCount > 0, let group = record.group {
            Task { await fetcher.releaseAll(refs: [], groups: [group]) }
        } else {
            Task { await fetcher.release(ref) }
        }
    }

    /// A downloaded playlist changed on the server: its download is a snapshot, so ask for
    /// the new one. Tracks that stayed keep their verified files (confirmed into the new
    /// snapshot); new tracks are fetched; tracks that left the playlist are removed unless
    /// something else still wants them.
    func refreshPlaylist(_ playlist: Playlist, tracks: [DownloadRequest]) {
        let records = allRecords().filter { $0.group?.kind == .playlist && $0.group?.id == playlist.id }
        guard let old = records.first?.group, old.revision != playlist.revision else { return }
        let group = DownloadGroup(kind: .playlist, id: playlist.id, revision: playlist.revision)
        let wanted = Set(tracks.map(\.ref))
        for record in records where !wanted.contains(record.ref) { remove(record) }
        for var request in tracks {
            request.group = group
            try? enqueue(request)
        }
        let kept = allRecords().filter { $0.group == group && $0.state == .completed }
        let fetcher = fetcher
        Task {
            await fetcher.release(group: old)
            for record in kept {
                guard let digest = record.expectedDigest else { continue }
                await fetcher.confirm(record.ref, group: group, profile: record.profile, digest: digest)
            }
        }
    }

    /// Albums and playlists are downloaded as their tracks, each with its own record.
    func enqueue(_ requests: [DownloadRequest]) {
        for request in requests { try? enqueue(request) }
    }

    /// Removes every download and tells the server, keeping the master key (unlike `eraseAll`).
    func removeAll() {
        let records = allRecords()
        let groups = Set(records.compactMap { record -> DownloadGroup? in
            guard var group = record.group else { return nil }
            group.revision = nil
            return group
        })
        let singles = records.filter { $0.group == nil && !$0.ref.isPublicPodcast }.map(\.ref)
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        for record in records where record.partCount == 0 {
            try? FileManager.default.removeItem(at: fileURL(record.fileName))
        }
        _ = try? database.writer.write { db in try DownloadRow.deleteAll(db) }
        broadcaster.send()
        let fetcher = fetcher
        Task { await fetcher.releaseAll(refs: singles, groups: Array(groups)) }
    }

    /// Any record, including the parts of a multi-file book.
    func downloadRecord(_ ref: MediaRef) -> DownloadRecord? { record(ref) }

    func settings() -> DownloadSettings {
        (try? database.codable(DownloadSettings.self, for: .downloadSettings)) ?? DownloadSettings()
    }

    func updateSettings(_ settings: DownloadSettings) {
        if settings.autoDownloadNewEpisodes, !self.settings().autoDownloadNewEpisodes {
            // Turned (back) on: only episodes published from now on, not everything since it
            // was turned off.
            try? database.setCodable(clock.now(), for: .autoDownloadCheckpoint)
        }
        try? database.setCodable(settings, for: .downloadSettings)
        // Stop anything the new settings forbid; let anything they now allow continue.
        holdForWiFi(settings)
        schedule(retryStorage: true)
        broadcaster.send()
    }

    // MARK: Integration

    /// The encrypted file for a finished download, if it can actually be decrypted on this
    /// device. No time limit: it plays however long the device has been offline.
    func playableFile(for ref: MediaRef) -> URL? {
        guard let record = record(ref), record.state == .completed, record.partCount == 0 else { return nil }
        let url = fileURL(record.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            markUnreadable(record)
            return nil
        }
        do {
            _ = try EncryptedFileReader(url: url, keyring: keyring)
        } catch {
            markUnreadable(record)
            return nil
        }
        return url
    }

    func byteSource(forEncryptedFile url: URL) -> EncryptedFileByteSource {
        EncryptedFileByteSource(url: url, keyring: keyring)
    }

    /// Erases downloads for items the server deleted or this device lost access to.
    func purge(_ refs: Set<MediaRef>) {
        for ref in refs {
            if let record = record(ref) { remove(record) }
            // Parts of a book the server withdrew go with it.
            for part in allRecords() where part.isBookPart && part.group?.id == ref.id && ref.kind == part.ref.kind {
                remove(part)
            }
        }
        schedule(retryStorage: true)
    }

    /// Erases every download and destroys the master key (sign-out, revocation, grant loss).
    func eraseAll() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        _ = try? database.writer.write { db in try DownloadRow.deleteAll(db) }
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        try? keyring.destroyMasterKey()
        broadcaster.send()
    }

    /// Erases downloads for kinds the account no longer grants.
    func enforceGrants(_ allowed: Set<MediaKind>) {
        purge(Set(allRecords().map(\.ref).filter { !$0.isPublicPodcast && !allowed.contains($0.kind) }))
    }

    /// Keeps downloads in line with the account: everything goes on sign-out or revocation
    /// (also handled by the account repository), and kinds whose grant was removed are erased.
    func follow(_ account: any AccountRepository) async {
        start()
        let updates = account.stateUpdates()
        apply(await account.state())
        for await state in updates { apply(state) }
    }

    private func apply(_ state: AccountState) {
        switch state {
        case .signedIn(let account): enforceGrants(Set(account.grants.map(\.kind)))
        case .signedOut, .revoked: if !allRecords().isEmpty { eraseAll() }
        // Kept: a disabled account may be re-enabled, and re-enrolling the same server keeps
        // the library.
        case .disabled, .needsReenrollment: break
        }
    }

    func fileURL(_ fileName: String) -> URL {
        directory.appending(path: fileName)
    }

    // MARK: Scheduling

    private func schedule(retryStorage: Bool = false) {
        let status = network.current()
        let settings = settings()
        var records = allRecords()
        if retryStorage {
            for index in records.indices where records[index].state == .waitingForStorage {
                records[index].state = .queued
                save(records[index])
            }
        }
        for var record in records where record.partCount == 0 && (record.state == .queued || record.state == .waitingForWiFi) {
            guard tasks[record.ref] == nil else { continue }
            guard status.isReachable else { continue }
            if settings.waitsForWiFi(record.ref.kind, on: status) {
                if record.state != .waitingForWiFi {
                    record.state = .waitingForWiFi
                    save(record)
                }
                continue
            }
            guard tasks.count < Self.maxConcurrent else { continue }
            if record.state != .queued {
                record.state = .queued
                save(record)
            }
            let ref = record.ref
            tasks[ref] = Task { await self.run(ref) }
        }
    }

    static func profile(for kind: MediaKind, settings: DownloadSettings, status: NetworkStatus) -> AudioProfile {
        settings.profile(for: kind, onCellular: status.isExpensive && settings.downloadsOverCellular(kind))
    }

    private func networkChanged() {
        holdForWiFi(settings())
        schedule()
    }

    /// Pauses in-flight transfers of every kind that may not download on the current network.
    private func holdForWiFi(_ settings: DownloadSettings) {
        let status = network.current()
        for (ref, task) in tasks where settings.waitsForWiFi(ref.kind, on: status) {
            task.cancel()
            tasks[ref] = nil
            if var record = record(ref) {
                record.state = .waitingForWiFi
                save(record)
            }
        }
    }

    // MARK: Transfer

    private func run(_ ref: MediaRef) async {
        defer {
            if !Task.isCancelled {
                tasks[ref] = nil
                schedule()
            }
        }
        // pause/cancel/Wi-Fi hold may have run between scheduling and now: never resurrect
        // a record they already moved on.
        guard !Task.isCancelled, var record = record(ref), record.state == .queued else { return }
        do {
            record.state = .downloading
            // The quality of the network the transfer actually starts on. A partial file at
            // another profile is a different file: start it again rather than mix the two.
            let wanted = ref.isPublicPodcast ? AudioProfile.original
                : Self.profile(for: ref.kind, settings: settings(), status: network.current())
            // Public feeds provide a URL without a stable audio revision. Restart an interrupted
            // transfer so a publisher update cannot mix bytes from two files.
            if record.profile != wanted || ref.isPublicPodcast {
                try? FileManager.default.removeItem(at: fileURL(record.fileName))
                record.profile = wanted
                record.receivedBytes = 0
                record.totalBytes = nil
                record.expectedDigest = nil
                if record.isBookPart, let group = record.group, var book = self.record(MediaRef(ref.kind, group.id)), book.profile != wanted {
                    book.profile = wanted
                    save(book)
                }
            }
            save(record)

            let publicTransfer: PublicPodcastTransfer?
            let info: MediaContentInfo
            if let url = record.publicPodcast?.episode.audioURL {
                let transfer = try await PublicPodcastTransfer.open(url)
                publicTransfer = transfer
                info = transfer.info
            } else {
                publicTransfer = nil
                info = try await fetcher.contentInfo(for: ref, group: record.group, profile: record.profile)
            }
            defer { publicTransfer?.bytes.task.cancel() }
            try Task.checkCancellation()
            guard let current = self.record(ref) else { return }
            record = current
            record.totalBytes = info.length
            record.contentType = info.contentType
            record.expectedDigest = record.expectedDigest ?? info.digest

            // A live transcode has no length or digest and can't be resumed: never store one.
            guard (publicTransfer != nil || info.isByteRangeAccessSupported), info.length > 0 else {
                record.state = .failed
                record.failureReason = "This item isn't ready to download yet. Try again later."
                save(record)
                return
            }

            if let reason = storageBlock(for: record, total: info.length) {
                record.state = .waitingForStorage
                record.failureReason = reason
                save(record)
                return
            }

            guard EncryptedFileFormat.isValidContentType(info.contentType) else {
                record.state = .failed
                record.failureReason = "The server sent this item in a format Neptone can't store."
                save(record)
                return
            }

            let url = fileURL(record.fileName)
            let writer: EncryptedFileWriter
            if FileManager.default.fileExists(atPath: url.path),
               let resumed = try? EncryptedFileWriter.resume(at: url, keyring: keyring),
               resumed.header.contentType == info.contentType,
               resumed.durableLength <= info.length {
                writer = resumed
            } else {
                writer = try EncryptedFileWriter.create(at: url, keyring: keyring, contentType: info.contentType)
            }
            record.receivedBytes = writer.durableLength
            save(record)

            // A file that already ends in a final chunk (stopped during verification, or paused
            // after the last byte) goes straight to verification: appending to it would break it.
            if !writer.isFinalized {
                if let publicTransfer {
                    try await append(publicTransfer, to: writer, record: &record)
                } else {
                    let chunks = fetcher.bytes(for: ref, group: record.group, profile: record.profile,
                                               from: writer.durableLength, length: info.length)
                    try await append(chunks, to: writer, record: &record)
                }
                try Task.checkCancellation()
                try writer.finish()
            }
            record.receivedBytes = info.length
            record.state = .verifying
            save(record)

            let digest = try EncryptedFileReader(url: url, keyring: keyring).plaintextDigest()
            try Task.checkCancellation()
            if let expected = record.expectedDigest, expected.lowercased() != digest {
                try? FileManager.default.removeItem(at: url)
                record.attempts += 1
                record.receivedBytes = 0
                if record.attempts >= Self.maxVerificationAttempts {
                    record.state = .failed
                    record.failureReason = "The downloaded file didn't match the server's checksum."
                } else {
                    record.state = .queued
                }
            } else {
                record.state = .completed
                record.failureReason = nil
            }
            save(record)
            if record.state == .completed && !ref.isPublicPodcast {
                await fetcher.confirm(ref, group: record.group, profile: record.profile, digest: digest)
            }
        } catch is CancellationError {
            // pause / cancel / Wi-Fi hold already recorded the new state.
        } catch {
            guard !Task.isCancelled, var latest = self.record(ref) else { return }
            if !network.current().isReachable {
                latest.state = .queued
            } else {
                latest.state = .failed
                latest.failureReason = Self.describe(error)
            }
            save(latest)
        }
    }

    private func append<Chunks: AsyncSequence>(_ chunks: Chunks, to writer: EncryptedFileWriter,
                                               record: inout DownloadRecord) async throws where Chunks.Element == Data {
        var unsynced: Int64 = 0
        for try await data in chunks {
            try Task.checkCancellation()
            try writer.append(data)
            unsynced += Int64(data.count)
            if unsynced >= syncInterval {
                record.receivedBytes = try writer.synchronize()
                save(record)
                unsynced = 0
            }
        }
    }

    private func storageBlock(for record: DownloadRecord, total: Int64) -> String? {
        let others = allRecords().filter { $0.ref != record.ref && $0.partCount == 0 }
            .reduce(Int64(0)) { $0 + ($1.totalBytes ?? $1.receivedBytes) }
        if let cap = settings().storageCapBytes, others + total > cap {
            return "Downloads have reached the storage limit."
        }
        if let free = storage.availableBytes(), free - (total - record.receivedBytes) < Self.freeSpaceReserve {
            return "Not enough free space on this iPhone."
        }
        return nil
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case MediaDataError.notConnected: "Not connected to MediaVault."
        case MediaDataError.outOfRange: "The server sent an incomplete file."
        case is EncryptedFileFormat.FormatError: "The download couldn't be stored."
        case DownloadKeyring.KeyringError.missingMasterKey: Self.unreadableReason
        case let error as ServerDownloadError: error.reason
        default: "The download didn't finish."
        }
    }

    // MARK: Persistence

    private func allRecords() -> [DownloadRecord] {
        (try? database.writer.read { db in
            try DownloadRow.order(Column("createdAt"), Column("itemID")).fetchAll(db).map(\.record)
        }) ?? []
    }

    private func record(_ ref: MediaRef) -> DownloadRecord? {
        try? database.writer.read { db in
            try DownloadRow.fetchOne(db, key: ["kind": ref.kind.rawValue, "itemID": ref.id])?.record
        }
    }

    private func save(_ record: DownloadRecord, mirror: Bool = true) {
        var record = record
        record.updatedAt = clock.now()
        let row = DownloadRow(record)
        _ = try? database.writer.write { db in try row.save(db) }
        if mirror, record.isBookPart, let id = record.group?.id { mirrorBook(MediaRef(record.ref.kind, id)) }
        broadcaster.send()
    }

    private func parts(of book: DownloadRecord) -> [DownloadRecord] {
        allRecords().filter { $0.isBookPart && $0.group?.id == book.ref.id && $0.ref.kind == book.ref.kind }
    }

    /// A multi-file book is complete only when every part verified; otherwise it shows the
    /// state that needs attention first.
    private func mirrorBook(_ ref: MediaRef) {
        guard var book = record(ref), book.partCount > 0 else { return }
        let parts = parts(of: book)
        let states = parts.map(\.state)
        let state: DownloadState
        if parts.count == book.partCount, states.allSatisfy({ $0 == .completed }) {
            state = .completed
        } else if states.contains(.failed) {
            state = .failed
        } else if states.contains(.waitingForStorage) {
            state = .waitingForStorage
        } else if states.contains(.waitingForWiFi) {
            state = .waitingForWiFi
        } else if states.contains(.downloading) || states.contains(.verifying) {
            state = .downloading
        } else if !states.isEmpty, states.allSatisfy({ $0 == .paused || $0 == .completed }), states.contains(.paused) {
            state = .paused
        } else {
            state = .queued
        }
        book.state = state
        book.failureReason = parts.first { $0.state == .failed || $0.state == .waitingForStorage }?.failureReason
        book.receivedBytes = parts.reduce(0) { $0 + $1.receivedBytes }
        let totals = parts.compactMap(\.totalBytes)
        book.totalBytes = totals.count == parts.count ? totals.reduce(0, +) : nil
        book.contentType = parts.first?.contentType
        book.updatedAt = clock.now()
        let row = DownloadRow(book)
        _ = try? database.writer.write { db in try row.save(db) }
    }

    private func remove(_ record: DownloadRecord) {
        tasks.removeValue(forKey: record.ref)?.cancel()
        if record.partCount > 0 {
            for part in parts(of: record) { remove(part) }
        } else {
            try? FileManager.default.removeItem(at: fileURL(record.fileName))
        }
        _ = try? database.writer.write { db in
            try DownloadRow.deleteOne(db, key: ["kind": record.ref.kind.rawValue, "itemID": record.ref.id])
        }
        broadcaster.send()
    }

    static let unreadableReason = "This download can no longer be read on this iPhone. Download it again."

    /// The file can't be decrypted (master key gone, file damaged or missing): delete it and
    /// leave a failed record whose Resume downloads it again under a new key.
    private func markUnreadable(_ record: DownloadRecord) {
        tasks.removeValue(forKey: record.ref)?.cancel()
        try? FileManager.default.removeItem(at: fileURL(record.fileName))
        var updated = record
        updated.receivedBytes = 0
        updated.attempts = 0
        if record.state == .completed || record.state == .verifying {
            updated.state = .failed
            updated.failureReason = Self.unreadableReason
        }
        save(updated)
    }

    private func removeOrphanedFiles() {
        let known = Set(allRecords().map(\.fileName).filter { !$0.isEmpty })
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where !known.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// Plays downloaded copies when they exist, otherwise streams.
struct DownloadAwareSourceResolver: PlayableSourceResolver {
    let downloads: DownloadManager
    let fallback: any PlayableSourceResolver

    func source(for ref: MediaRef) async -> PlayableSource {
        if let url = await downloads.playableFile(for: ref) { return .encryptedFile(url) }
        if ref.isPublicPodcast { return .unavailable("This episode isn't downloaded.") }
        return await fallback.source(for: ref)
    }
}
