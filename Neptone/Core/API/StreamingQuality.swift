import Foundation

/// Picks the profile to stream from the listener's quality settings, the current network and
/// the representations the server offers (`…/representations`). Uncached transcodes are
/// served live by the server and cached ones by byte range; the transport handles both, so
/// only the profile is chosen here. Falls back to the original file when the server can't
/// say what it offers.
actor StreamingProfileSelector {
    private let api: NeptoneAPI
    private let database: AppDatabase
    private let network: any NetworkMonitoring
    private let lifetime: TimeInterval
    private var offered: [MediaRef: (profiles: [AudioProfile], fetched: Date)] = [:]

    init(http: any AuthenticatedHTTP, database: AppDatabase, network: any NetworkMonitoring, lifetime: TimeInterval = 600) {
        api = NeptoneAPI(http: http)
        self.database = database
        self.network = network
        self.lifetime = lifetime
    }

    func quality() -> PlaybackQuality {
        (try? database.codable(PlaybackQuality.self, for: .playbackQuality)) ?? PlaybackQuality()
    }

    func setQuality(_ quality: PlaybackQuality) {
        try? database.setCodable(quality, for: .playbackQuality)
    }

    /// Streaming on cellular is turned off and this iPhone is on cellular.
    func isStreamingBlocked() -> Bool {
        !quality().streamOnCellular && network.current().isExpensive
    }

    /// The playable ref (a book becomes its first track: the server streams book tracks) and
    /// the profile to ask for.
    func choose(for ref: MediaRef) async -> (ref: MediaRef, profile: AudioProfile) {
        let target = await streamRef(for: ref)
        let quality = quality().quality(for: ref.kind, onCellular: network.current().isExpensive)
        guard quality != .original else { return (target, .original) }
        let bookID = ref.kind == .audiobooks ? await self.bookID(containing: target.id) ?? ref.id : nil
        let profiles = await offeredProfiles(for: target, bookID: bookID)
        guard !profiles.isEmpty else { return (target, .original) }
        return (target, quality.resolve(for: ref.kind, offered: profiles))
    }

    private func streamRef(for ref: MediaRef) async -> MediaRef {
        guard ref.kind == .audiobooks else { return ref }
        let book = try? await database.writer.read { db in try Book.fetchOne(db, key: ref.id) }
        guard let track = book?.tracks.first else { return ref }
        return MediaRef(.audiobooks, track.id)
    }

    /// A multi-track book plays its files by track id; representations are listed per book.
    private func bookID(containing trackID: String) async -> String? {
        try? await database.writer.read { db in
            try Book.filter(sql: "tracks LIKE ?", arguments: ["%\"" + trackID + "\"%"]).fetchAll(db)
                .first { $0.tracks.contains { $0.id == trackID } }?.id
        }
    }

    private func offeredProfiles(for ref: MediaRef, bookID: String?) async -> [AudioProfile] {
        if let cached = offered[ref], Date().timeIntervalSince(cached.fetched) < lifetime { return cached.profiles }
        let profiles = (try? await fetch(ref, bookID: bookID)) ?? []
        offered[ref] = (profiles, Date())
        return profiles
    }

    private func fetch(_ ref: MediaRef, bookID: String?) async throws -> [AudioProfile] {
        let representations: [Schemas.Representation]
        switch ref.kind {
        case .music:
            let (output, _) = try await api.call { client in try await client.listMusicTrackRepresentations(path: .init(id: ref.id)) }
            guard case .ok(let ok) = output else { return [] }
            representations = try ok.body.json.representations
        case .podcasts:
            let (output, _) = try await api.call { client in try await client.listEpisodeRepresentations(path: .init(id: ref.id)) }
            guard case .ok(let ok) = output else { return [] }
            representations = try ok.body.json.representations
        case .audiobooks:
            guard let bookID else { return [] }
            let (output, _) = try await api.call { client in try await client.listBookRepresentations(path: .init(id: bookID)) }
            guard case .ok(let ok) = output else { return [] }
            representations = try ok.body.json.tracks.first { $0.trackId == ref.id }?.representations ?? []
        }
        return representations.map { AudioProfile($0.profile.rawValue) }
    }
}

/// Streams at the selected profile.
/// Where Settings › Streaming reads and writes the listener's choices.
protocol StreamingQualityStore: Sendable {
    func quality() -> PlaybackQuality
    func setQuality(_ quality: PlaybackQuality)
}

struct StoreStreamingQuality: StreamingQualityStore {
    let database: AppDatabase

    func quality() -> PlaybackQuality {
        (try? database.codable(PlaybackQuality.self, for: .playbackQuality)) ?? PlaybackQuality()
    }

    func setQuality(_ quality: PlaybackQuality) {
        try? database.setCodable(quality, for: .playbackQuality)
    }
}

/// The demo catalog's choices, kept for the session.
final class InMemoryStreamingQuality: StreamingQualityStore, @unchecked Sendable {
    private let lock = NSLock()
    private var current = PlaybackQuality()

    func quality() -> PlaybackQuality { lock.withLock { current } }
    func setQuality(_ quality: PlaybackQuality) { lock.withLock { current = quality } }
}

struct QualitySourceResolver: PlayableSourceResolver {
    let selector: StreamingProfileSelector

    func source(for ref: MediaRef) async -> PlayableSource {
        if await selector.isStreamingBlocked() {
            return .unavailable("Streaming on cellular is off. Turn it on in Settings › Streaming, or download this to play it.")
        }
        let choice = await selector.choose(for: ref)
        return .remote(choice.ref, profile: choice.profile)
    }
}
