import Foundation

/// A server encoding of an item's audio, by its contract name (`?profile=`): `original`, `flac`,
/// `320`, `160`, `96` (music) or `64`, `32`, `24` (spoken). Open: a newer server's profile
/// name round-trips unchanged.
struct AudioProfile: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }
    init(_ rawValue: String) { self.rawValue = rawValue }

    init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static let original = AudioProfile("original")
    static let flac = AudioProfile("flac")

    /// Target bitrate in kbps; nil for `original` and `flac`.
    var kbps: Int? { Int(rawValue) }

    var description: String { rawValue }

    var title: String {
        switch self {
        case .original: "Original"
        case .flac: "Lossless"
        default: kbps.map { "\($0) kbps" } ?? rawValue
        }
    }

    /// "320 kbps · Opus", "Lossless · FLAC", "Original · as published": the label quality
    /// pickers show, with the server's codecs (`/v1/me` `transcoding`).
    func label(lossyCodec: String?) -> String {
        switch self {
        case .original: "Original"
        case .flac: "Lossless · FLAC"
        default: kbps.map { "\($0) kbps · \(Self.codecName(lossyCodec))" } ?? rawValue
        }
    }

    static func codecName(_ codec: String?) -> String {
        switch codec {
        case "aac": "AAC"
        case "opus-mp4", "opus-ogg", "opus-caf", nil: "Opus"
        case let other?: other.uppercased()
        }
    }

    /// The best of `offered` at or below this profile; when nothing lossy is that small, the
    /// smallest lossy profile above it (Data Saver never pulls the original while a lossy
    /// profile is offered). `original` only when no lossy profile is offered. Lossless falls
    /// back to the highest lossy profile offered.
    func resolve(offered: [AudioProfile]) -> AudioProfile {
        guard self != .original else { return .original }
        if offered.contains(self) { return self }
        let target = kbps ?? Int.max
        let lossy = offered.compactMap { profile in profile.kbps.map { (profile, $0) } }
        if let lower = lossy.filter({ $0.1 <= target }).max(by: { $0.1 < $1.1 }) { return lower.0 }
        return lossy.min { $0.1 < $1.1 }?.0 ?? .original
    }

    /// The contract's ladder per kind, best first.
    static func ladder(for kind: MediaKind) -> [AudioProfile] {
        switch kind {
        case .music: ["original", "flac", "320", "160", "96", "24"].map { AudioProfile($0) }
        case .podcasts, .audiobooks: ["original", "64", "32", "24"].map { AudioProfile($0) }
        }
    }
}

/// The listener's quality choice. Resolved per kind to a server profile, then to one the item
/// actually offers (`…/representations`).
enum AudioQuality: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case original
    case high
    case standard
    case low

    var id: Self { self }

    var title: String {
        switch self {
        case .original: "Original"
        case .high: "High"
        case .standard: "Standard"
        case .low: "Data Saver"
        }
    }

    var detail: String {
        switch self {
        case .original: "As published on the server"
        case .high: "320 kbps music, 64 kbps spoken"
        case .standard: "160 kbps music, 32 kbps spoken"
        case .low: "96 kbps music, 24 kbps spoken"
        }
    }

    /// The profile this quality asks for.
    func profile(for kind: MediaKind) -> AudioProfile {
        switch (self, kind) {
        case (.original, _): .original
        case (.high, .music): AudioProfile("320")
        case (.standard, .music): AudioProfile("160")
        case (.low, .music): AudioProfile("96")
        case (.high, _): AudioProfile("64")
        case (.standard, _): AudioProfile("32")
        case (.low, _): AudioProfile("24")
        }
    }

    /// The best offered profile at or below this quality's target (see `AudioProfile.resolve`).
    func resolve(for kind: MediaKind, offered: [AudioProfile]) -> AudioProfile {
        profile(for: kind).resolve(offered: offered)
    }
}

enum DownloadState: String, Hashable, Sendable, Codable {
    case queued
    case downloading
    case paused
    case verifying
    case completed
    case failed
    /// Its kind downloads on Wi-Fi only, and the network is cellular or expensive.
    case waitingForWiFi
    /// Blocked by the storage cap or low free space.
    case waitingForStorage

    var isActive: Bool { self == .queued || self == .downloading || self == .verifying }
}

struct DownloadRequest: Hashable, Sendable {
    var ref: MediaRef
    var title: String
    var audioVersion: AudioVersion
    /// SHA-256 of the plaintext as published by the server, if known up front.
    var expectedDigest: String?
    /// The server download this item is part of: an album or playlist the server expands, or
    /// the book a part belongs to. nil asks for the item on its own.
    var group: DownloadGroup? = nil
    /// The files of a book with several tracks. Each becomes its own (hidden) record; the
    /// book's record shows their combined state and is only complete when every part is.
    var parts: [DownloadPart] = []
}

/// One file of a multi-file book download.
struct DownloadPart: Hashable, Sendable {
    /// The book track's id (its playable ref is `MediaRef(.audiobooks, id)`).
    var id: String
    var audioVersion: AudioVersion
}

/// A server download that expands to several files (`POST /me/downloads` kinds `book`,
/// `album`, `playlist`). A playlist download is a snapshot of the playlist at `revision`.
struct DownloadGroup: Hashable, Sendable, Codable {
    enum Kind: String, Hashable, Sendable, Codable {
        case book
        case album
        case playlist
    }

    var kind: Kind
    var id: String
    var revision: Revision?

    /// Same server item, whatever the revision.
    func isSameItem(as other: DownloadGroup?) -> Bool { other?.kind == kind && other?.id == id }
}

struct DownloadRecord: Identifiable, Hashable, Sendable, Codable {
    var ref: MediaRef
    var title: String
    var profile: AudioProfile
    var state: DownloadState
    var audioVersion: AudioVersion
    var expectedDigest: String?
    var totalBytes: Int64?
    /// Plaintext bytes durably written to the encrypted file.
    var receivedBytes: Int64
    var contentType: String?
    var fileName: String
    var attempts: Int
    var failureReason: String?
    var createdAt: Date
    var updatedAt: Date
    var group: DownloadGroup? = nil
    /// > 0 for a multi-file book: the record has no file of its own and mirrors its parts.
    var partCount = 0

    var id: MediaRef { ref }

    /// A file of a multi-file book: kept out of the downloads list, which shows the book.
    var isBookPart: Bool { group?.kind == .book && group?.id != ref.id }

    var fractionCompleted: Double {
        guard let totalBytes, totalBytes > 0 else { return 0 }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }
}

struct DownloadSettings: Hashable, Sendable, Codable {
    /// nil means no cap beyond the device's free space.
    var storageCapBytes: Int64? = 10 * 1_024 * 1_024 * 1_024
    var musicProfile: AudioQuality = .high
    var podcastProfile: AudioQuality = .standard
    var audiobookProfile: AudioQuality = .standard
    /// Off (the default): that kind downloads on Wi-Fi only and waits for Wi-Fi on cellular.
    var musicOverCellular = false
    var podcastsOverCellular = false
    var audiobooksOverCellular = false
    /// Used instead of the kind's quality when that kind downloads over cellular.
    var musicCellularProfile: AudioQuality = .low
    var podcastCellularProfile: AudioQuality = .low
    var audiobookCellularProfile: AudioQuality = .low
    /// Download new episodes of followed shows automatically (they follow the podcast
    /// cellular setting).
    var autoDownloadNewEpisodes = false
    /// Followed shows left out of auto-download.
    var autoDownloadExcludedShows: Set<String> = []
    /// Profiles picked from the server's ladder (`/v1/me` `transcoding.profiles`), keyed by
    /// `profileKey(for:onCellular:)`; they replace the fixed qualities above.
    var profileChoices: [String: AudioProfile] = [:]

    func autoDownloads(show id: String) -> Bool {
        autoDownloadNewEpisodes && !autoDownloadExcludedShows.contains(id)
    }

    static func qualityKeyPath(for kind: MediaKind, onCellular: Bool) -> WritableKeyPath<DownloadSettings, AudioQuality> {
        switch (kind, onCellular) {
        case (.music, false): \.musicProfile
        case (.podcasts, false): \.podcastProfile
        case (.audiobooks, false): \.audiobookProfile
        case (.music, true): \.musicCellularProfile
        case (.podcasts, true): \.podcastCellularProfile
        case (.audiobooks, true): \.audiobookCellularProfile
        }
    }

    static func overCellularKeyPath(for kind: MediaKind) -> WritableKeyPath<DownloadSettings, Bool> {
        switch kind {
        case .music: \.musicOverCellular
        case .podcasts: \.podcastsOverCellular
        case .audiobooks: \.audiobooksOverCellular
        }
    }

    /// `music`, `podcasts`, `audiobooks`, or `cellular.<kind>` for a cellular choice.
    static func profileKey(for kind: MediaKind, onCellular: Bool) -> String {
        onCellular ? "cellular.\(kind.rawValue)" : kind.rawValue
    }

    func downloadsOverCellular(_ kind: MediaKind) -> Bool {
        self[keyPath: Self.overCellularKeyPath(for: kind)]
    }

    /// Whether an item of this kind must wait for Wi-Fi on this network.
    func waitsForWiFi(_ kind: MediaKind, on status: NetworkStatus) -> Bool {
        status.isExpensive && !downloadsOverCellular(kind)
    }

    func quality(for kind: MediaKind, onCellular: Bool) -> AudioQuality {
        self[keyPath: Self.qualityKeyPath(for: kind, onCellular: onCellular)]
    }

    func profile(for kind: MediaKind, onCellular: Bool) -> AudioProfile {
        profileChoices[Self.profileKey(for: kind, onCellular: onCellular)]
            ?? quality(for: kind, onCellular: onCellular).profile(for: kind)
    }

    init() {}

    /// Before per-kind cellular choices: one Wi-Fi-only switch and one cellular quality (and
    /// ladder choice under `cellular`) for every kind.
    private enum LegacyKeys: String, CodingKey { case wifiOnly, cellularProfile }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let defaults = DownloadSettings()
        storageCapBytes = try container.decodeIfPresent(Int64.self, forKey: .storageCapBytes)
        musicProfile = try container.decodeIfPresent(AudioQuality.self, forKey: .musicProfile) ?? defaults.musicProfile
        podcastProfile = try container.decodeIfPresent(AudioQuality.self, forKey: .podcastProfile) ?? defaults.podcastProfile
        audiobookProfile = try container.decodeIfPresent(AudioQuality.self, forKey: .audiobookProfile) ?? defaults.audiobookProfile
        let overCellular = try legacy.decodeIfPresent(Bool.self, forKey: .wifiOnly).map { !$0 } ?? false
        musicOverCellular = try container.decodeIfPresent(Bool.self, forKey: .musicOverCellular) ?? overCellular
        podcastsOverCellular = try container.decodeIfPresent(Bool.self, forKey: .podcastsOverCellular) ?? overCellular
        audiobooksOverCellular = try container.decodeIfPresent(Bool.self, forKey: .audiobooksOverCellular) ?? overCellular
        let cellular = try legacy.decodeIfPresent(AudioQuality.self, forKey: .cellularProfile) ?? defaults.musicCellularProfile
        musicCellularProfile = try container.decodeIfPresent(AudioQuality.self, forKey: .musicCellularProfile) ?? cellular
        podcastCellularProfile = try container.decodeIfPresent(AudioQuality.self, forKey: .podcastCellularProfile) ?? cellular
        audiobookCellularProfile = try container.decodeIfPresent(AudioQuality.self, forKey: .audiobookCellularProfile) ?? cellular
        autoDownloadNewEpisodes = try container.decodeIfPresent(Bool.self, forKey: .autoDownloadNewEpisodes) ?? false
        autoDownloadExcludedShows = try container.decodeIfPresent(Set<String>.self, forKey: .autoDownloadExcludedShows) ?? []
        profileChoices = try container.decodeIfPresent([String: AudioProfile].self, forKey: .profileChoices) ?? [:]
        if let shared = profileChoices.removeValue(forKey: "cellular") {
            for kind in MediaKind.allCases {
                // The old choice came from one ladder: spoken kinds take the nearest of theirs.
                let spokenCap = kind != .music && (shared == .flac || (shared.kbps ?? 0) > 64)
                let key = Self.profileKey(for: kind, onCellular: true)
                if profileChoices[key] == nil { profileChoices[key] = spokenCap ? AudioProfile("64") : shared }
            }
        }
    }

    static let storageCapChoices: [Int64?] = [
        1 * 1_024 * 1_024 * 1_024,
        5 * 1_024 * 1_024 * 1_024,
        10 * 1_024 * 1_024 * 1_024,
        25 * 1_024 * 1_024 * 1_024,
        nil
    ]
}

/// Whether downloaded media may be played right now under the 30-day offline rule.
enum OfflineAvailability: Hashable, Sendable {
    case available(daysRemaining: Int)
    /// More than 30 days since the last successful server check.
    case lockedUntilReconnect
}

/// Streaming quality, separate from downloads: a Wi-Fi and a cellular choice per kind, and
/// whether to stream on cellular at all.
struct PlaybackQuality: Hashable, Sendable, Codable {
    struct Choice: Hashable, Sendable, Codable {
        var wifi: AudioQuality = .original
        var cellular: AudioQuality = .standard
        /// Profiles picked from the server's ladder; they replace the qualities above.
        var wifiProfile: AudioProfile?
        var cellularProfile: AudioProfile?
    }

    var music = Choice()
    var podcasts = Choice()
    var audiobooks = Choice()
    /// Off: nothing streams on cellular (downloads still play).
    var streamOnCellular = true

    init() {}

    /// The same choice for every kind.
    init(wifi: AudioQuality, cellular: AudioQuality) {
        music = Choice(wifi: wifi, cellular: cellular)
        podcasts = music
        audiobooks = music
    }

    subscript(kind: MediaKind) -> Choice {
        get {
            switch kind {
            case .music: music
            case .podcasts: podcasts
            case .audiobooks: audiobooks
            }
        }
        set {
            switch kind {
            case .music: music = newValue
            case .podcasts: podcasts = newValue
            case .audiobooks: audiobooks = newValue
            }
        }
    }

    func quality(for kind: MediaKind, onCellular: Bool) -> AudioQuality {
        onCellular ? self[kind].cellular : self[kind].wifi
    }

    /// The server profile to ask for.
    func profile(for kind: MediaKind, onCellular: Bool) -> AudioProfile {
        let choice = self[kind]
        let picked = onCellular ? choice.cellularProfile : choice.wifiProfile
        return picked ?? quality(for: kind, onCellular: onCellular).profile(for: kind)
    }

    private enum CodingKeys: String, CodingKey { case music, podcasts, audiobooks, streamOnCellular, wifi, cellular }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Before per-kind choices: one Wi-Fi and one cellular quality for everything.
        if let wifi = try container.decodeIfPresent(AudioQuality.self, forKey: .wifi) {
            self.init(wifi: wifi, cellular: try container.decodeIfPresent(AudioQuality.self, forKey: .cellular) ?? .standard)
        } else {
            self.init()
        }
        music = try container.decodeIfPresent(Choice.self, forKey: .music) ?? music
        podcasts = try container.decodeIfPresent(Choice.self, forKey: .podcasts) ?? podcasts
        audiobooks = try container.decodeIfPresent(Choice.self, forKey: .audiobooks) ?? audiobooks
        streamOnCellular = try container.decodeIfPresent(Bool.self, forKey: .streamOnCellular) ?? true
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(music, forKey: .music)
        try container.encode(podcasts, forKey: .podcasts)
        try container.encode(audiobooks, forKey: .audiobooks)
        try container.encode(streamOnCellular, forKey: .streamOnCellular)
    }
}
