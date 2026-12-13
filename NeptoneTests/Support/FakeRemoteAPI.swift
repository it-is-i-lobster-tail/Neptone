import Foundation
@testable import Neptone

/// An in-process NeptoneD stand-in with the server semantics the sync engine relies on:
/// a sequenced change log with bounded history, conditional progress writes and idempotency-key
/// deduplication. Failures can be scripted per send.
actor FakeRemoteAPI: RemoteAPI {
    enum SendFailure {
        /// Fails before the server does anything.
        case transientBeforeApply
        /// The server applies the write, then the response is lost.
        case lostResponse
    }

    private struct Change {
        let sequence: Int
        let key: String
        let entity: CatalogEntity?
        let deletion: EntityKey?
    }

    private var current: [String: CatalogEntity] = [:]
    private var log: [Change] = []
    private var sequence = 0
    private var oldestRetained = 0
    private(set) var serverProgress: [MediaRef: ServerProgress] = [:]
    private var processed: [UUID: (OutboxMutation, MutationReceipt)] = [:]
    private var failures: [SendFailure] = []
    private(set) var sentKeys: [UUID] = []
    private(set) var appliedMutations: [OutboxMutation] = []
    private(set) var fetchCursors: [String?] = []
    var revoked = false
    /// The server's clock, stamped on every response (nil simulates a transport that doesn't
    /// supply one).
    var serverClock: Date? = Date(timeIntervalSince1970: 1_800_000_000)

    func setServerClock(_ date: Date?) { serverClock = date }

    // MARK: Server-side changes

    func publish(_ entities: [CatalogEntity]) {
        for entity in entities {
            let key = Self.key(for: entity)
            current[key] = entity
            sequence += 1
            log.append(Change(sequence: sequence, key: key, entity: entity, deletion: nil))
            if case .progress(let progress) = entity {
                serverProgress[progress.ref] = ServerProgress(
                    position: progress.position, isFinished: progress.isFinished, revision: progress.serverRevision ?? Rev.n(0))
            }
        }
    }

    func delete(_ keys: [EntityKey]) {
        for key in keys {
            let name = "\(key.type.rawValue):\(key.id)"
            current[name] = nil
            sequence += 1
            log.append(Change(sequence: sequence, key: name, entity: nil, deletion: key))
        }
    }

    /// Another device writes a position (bumping the revision).
    func otherDeviceSetsProgress(_ ref: MediaRef, position: TimeInterval) {
        let revision = Rev.next(serverProgress[ref]?.revision)
        publish([.progress(PlaybackProgress(ref: ref, position: position, isFinished: false, updatedAt: Date(), serverRevision: revision))])
    }

    /// Drops history so older cursors expire.
    func compactHistory() {
        oldestRetained = sequence
        log.removeAll()
    }

    func failNextSends(_ scripted: [SendFailure]) {
        failures = scripted
    }

    func setRevoked(_ value: Bool) {
        revoked = value
    }

    // MARK: RemoteAPI

    func fetchChanges(since cursor: String?, limit: Int) async throws -> ChangePage {
        fetchCursors.append(cursor)
        if revoked { throw RemoteAPIError.deviceRevoked }

        if cursor == nil || cursor!.hasPrefix("snap:") {
            // Snapshot paging: "snap:<offset>:<sequence at snapshot start>".
            let parts = cursor?.split(separator: ":") ?? []
            let offset = parts.count == 3 ? Int(parts[1])! : 0
            let snapshotSequence = parts.count == 3 ? Int(parts[2])! : sequence
            let entities = current.keys.sorted().map { current[$0]! }
            let slice = Array(entities.dropFirst(offset).prefix(limit))
            let end = offset + slice.count
            let hasMore = end < entities.count
            return ChangePage(upserts: slice, deletions: [],
                              nextCursor: hasMore ? "snap:\(end):\(snapshotSequence)" : "seq:\(snapshotSequence)",
                              hasMore: hasMore, serverTime: serverClock)
        }

        guard let from = Int(cursor!.dropFirst(4)) else { throw RemoteAPIError.rejected(status: 400, code: "bad_cursor") }
        guard from >= oldestRetained else { throw RemoteAPIError.cursorExpired }
        let pending = log.filter { $0.sequence > from }
        let slice = Array(pending.prefix(limit))
        let last = slice.last?.sequence ?? from
        return ChangePage(
            upserts: slice.compactMap(\.entity),
            deletions: slice.compactMap(\.deletion),
            nextCursor: "seq:\(last)",
            hasMore: pending.count > slice.count,
            serverTime: serverClock
        )
    }

    func send(_ mutation: OutboxMutation, idempotencyKey: UUID) async throws -> MutationReceipt {
        sentKeys.append(idempotencyKey)
        if revoked { throw RemoteAPIError.deviceRevoked }
        let failure = failures.isEmpty ? nil : failures.removeFirst()
        if failure == .transientBeforeApply { throw RemoteAPIError.transient("offline") }

        if let (earlier, receipt) = processed[idempotencyKey] {
            guard earlier == mutation else { throw RemoteAPIError.rejected(status: 422, code: "idempotency_key_reused") }
            if failure == .lostResponse { throw RemoteAPIError.transient("response lost") }
            var replay = receipt
            replay.serverTime = serverClock
            return replay
        }

        let receipt: MutationReceipt
        switch mutation {
        case .setProgress(let ref, let position, let isFinished, let base):
            let existing = serverProgress[ref]
            if let existing, base != existing.revision { throw RemoteAPIError.preconditionFailed(existing) }
            if existing == nil, base != nil { throw RemoteAPIError.notFound }
            let revision = Rev.next(existing?.revision)
            publish([.progress(PlaybackProgress(ref: ref, position: position, isFinished: isFinished, updatedAt: Date(), serverRevision: revision))])
            receipt = MutationReceipt(newRevision: revision)
        case .addToPlaylist(let playlistID, let trackID):
            guard case .playlist(var playlist)? = current["playlist:\(playlistID)"] else { throw RemoteAPIError.notFound }
            playlist.trackIDs.append(trackID)
            playlist.revision = Rev.next(playlist.revision)
            publish([.playlist(playlist)])
            receipt = MutationReceipt(newRevision: playlist.revision)
        default:
            receipt = MutationReceipt(newRevision: nil)
        }
        processed[idempotencyKey] = (mutation, receipt)
        appliedMutations.append(mutation)
        if failure == .lostResponse { throw RemoteAPIError.transient("response lost") }
        var stamped = receipt
        stamped.serverTime = serverClock
        return stamped
    }

    private static func key(for entity: CatalogEntity) -> String {
        switch entity {
        case .artist(let value): "artist:\(value.id)"
        case .album(let value): "album:\(value.id)"
        case .track(let value): "track:\(value.id)"
        case .playlist(let value): "playlist:\(value.id)"
        case .show(let value): "show:\(value.id)"
        case .episode(let value): "episode:\(value.id)"
        case .book(let value): "book:\(value.id)"
        case .progress(let value): "progress:\(value.ref)"
        case .favorite(let ref): "favorite:\(ref)"
        case .collectionFavorite(let value): "collection-favorite:\(value.key)"
        case .bookmark(let value): "bookmark:\(value.id)"
        case .episodeQueue: "episode-queue"
        }
    }
}

enum Fixtures {
    static func track(_ id: String, title: String? = nil, number: Int = 1) -> Track {
        Track(id: id, title: title ?? "Track \(id)", artistID: "ar_1", artistName: "Artist",
              albumID: "al_1", albumTitle: "Album", trackNumber: number, duration: 180,
              audioVersion: ContentDigest.sha256(id), artwork: nil, releaseOrder: number)
    }

    static func book(_ id: String) -> Book {
        Book(id: id, title: "Book \(id)", authors: ["Author"], narrators: ["Narrator"], series: nil,
             artwork: nil, wideArtwork: nil, duration: 7_200, audioVersion: ContentDigest.sha256(id),
             chapters: [Chapter(id: "1", title: "One", start: 0), Chapter(id: "2", title: "Two", start: 3_600)],
             tracks: [], releaseOrder: 1, isNew: false)
    }

    static func episode(_ id: String) -> Episode {
        Episode(id: id, showID: "sh_1", showTitle: "Show", title: "Episode \(id)", number: 1, publishedOrder: 1,
                duration: 1_800, audioVersion: ContentDigest.sha256(id), artwork: nil, isNew: true)
    }
}

/// Collects values from `@Sendable` callbacks for assertions.
actor Recorder<Value: Sendable> {
    private(set) var values: [Value] = []
    func append(_ value: Value) { values.append(value) }
    func append(contentsOf more: [Value]) { values.append(contentsOf: more) }
}

/// Revisions are 32 lowercase hex characters on the wire.
enum Rev {
    static func n(_ value: Int) -> Revision { String(format: "%032x", value) }
    static func next(_ revision: Revision?) -> Revision { n((revision.flatMap { Int($0, radix: 16) } ?? 0) + 1) }
}
