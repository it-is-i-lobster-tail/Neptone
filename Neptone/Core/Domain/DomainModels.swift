import CryptoKit
import Foundation

// Domain models mirror what NeptoneD serves. Ids are opaque server strings and must never be
// parsed. Durations are seconds here; the wire format uses integer milliseconds and the
// generated client converts exactly once at the boundary.

/// The three media kinds are distinct backends. An audiobook is never a podcast.
extension MediaKind: Codable {}

/// Identifies one playable thing across the three backends.
struct MediaRef: Hashable, Sendable, Codable, CustomStringConvertible {
    let kind: MediaKind
    let id: String

    init(_ kind: MediaKind, _ id: String) {
        self.kind = kind
        self.id = id
    }

    static let publicPodcastPrefix = "public-podcast:"
    var isPublicPodcast: Bool { kind == .podcasts && id.hasPrefix(Self.publicPodcastPrefix) }

    var description: String { "\(kind.rawValue)/\(id)" }
}

/// Artwork is addressed by the digest of its bytes, never by a bundled asset name, so the
/// same image is cached once however many items share it.
struct ArtworkRef: Hashable, Sendable, Codable {
    /// `sha256:<64 lowercase hex>`.
    let contentHash: String

    init(contentHash: String) {
        self.contentHash = contentHash
    }
}

/// Digest of the audio bytes behind a playable item. A changed digest means the server
/// replaced the media: downloads are stale and saved positions may need reconciliation.
typealias AudioVersion = String

/// A server revision of per-account state (32 lowercase hex). Sent back as `If-Match: "<rev>"`.
typealias Revision = String

enum ContentDigest {
    static func sha256(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ string: String) -> String {
        sha256(Data(string.utf8))
    }
}

// MARK: Music

struct Artist: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var name: String
    var artwork: ArtworkRef?
}

struct Album: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var artistID: Artist.ID
    var artistName: String
    var artwork: ArtworkRef?
    var releaseOrder: Int
}

struct Track: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var artistID: Artist.ID
    var artistName: String
    var albumID: Album.ID?
    var albumTitle: String?
    var trackNumber: Int
    var discNumber: Int = 1
    var duration: TimeInterval
    var audioVersion: AudioVersion
    var artwork: ArtworkRef?
    var releaseOrder: Int
    /// The listener's 1–5 star rating (`PUT /me/ratings/music_track/{id}`); nil when unrated.
    var rating: Int? = nil

    var ref: MediaRef { MediaRef(.music, id) }
}

struct Playlist: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var trackIDs: [Track.ID]
    /// Server revision used for conditional writes; nil until the server has seen it.
    var revision: Revision?
    /// The server's entry id for each element of `trackIDs` (same order). Removing and
    /// reordering address entries, so a track listed twice stays unambiguous. Empty for
    /// playlists created on this device and not yet synced.
    var entryIDs: [String] = []
}

// MARK: Podcasts

struct Show: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var author: String?
    var artwork: ArtworkRef?
    var isFollowed = false
}

struct Episode: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var showID: Show.ID
    var showTitle: String
    var title: String
    var number: Int
    var publishedOrder: Int
    var duration: TimeInterval
    var audioVersion: AudioVersion
    var artwork: ArtworkRef?
    var isNew: Bool
    /// The audio edition positions refer to (`edition_id`). Nil while the episode has no audio.
    var editionID: String? = nil
    /// False when the server has no playable audio for it (pending, blocked, evicted).
    var isAvailable = true

    var ref: MediaRef { MediaRef(.podcasts, id) }
}

// MARK: Audiobooks

struct Chapter: Identifiable, Hashable, Sendable, Codable {
    let id: String
    let title: String
    let start: TimeInterval
}

/// One audio file of a book. A book's single listening timeline may span several files.
struct BookTrack: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var index: Int
    var start: TimeInterval
    var duration: TimeInterval
    var audioVersion: AudioVersion
}

struct BookSeries: Hashable, Sendable, Codable {
    var title: String
    var position: Int
}

struct Book: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var authors: [String]
    var narrators: [String]
    var series: BookSeries?
    var artwork: ArtworkRef?
    var wideArtwork: ArtworkRef?
    var duration: TimeInterval
    /// Media revision across all tracks.
    var audioVersion: AudioVersion
    var chapters: [Chapter]
    var tracks: [BookTrack]
    var releaseOrder: Int
    var isNew: Bool
    /// False after the operator removed it (kept so progress and history still resolve).
    var isAvailable = true

    var ref: MediaRef { MediaRef(.audiobooks, id) }

    /// The track containing a timeline position, and the offset inside it.
    func trackPosition(at position: TimeInterval) -> (track: BookTrack, offset: TimeInterval)? {
        guard let track = tracks.last(where: { $0.start <= position + 0.000_5 }) ?? tracks.first else { return nil }
        return (track, min(max(0, position - track.start), track.duration))
    }
}

// MARK: Listening state

struct PlaybackProgress: Hashable, Sendable, Codable {
    var ref: MediaRef
    var position: TimeInterval
    var isFinished: Bool
    var updatedAt: Date
    /// Revision of the server record this position was based on; nil if never synced.
    var serverRevision: Revision?
}

// MARK: Account

struct Grant: Hashable, Sendable, Codable {
    var libraryID: String
    var kind: MediaKind
}

struct ServerAccount: Hashable, Sendable, Codable {
    var serverName: String
    var apiAddress: String
    var deviceID: String
    var grants: [Grant]
    /// From `GET /v1/me`; nil until the first successful call.
    var displayName: String?
    /// Server modules (`audiobooks`, `podcast`, `music`, `downloads`, `transcoding`…).
    var features: Set<String>?
    /// Advertised by the authenticated /me response. Missing in older account snapshots.
    var durableCreates: Bool?
    var certificateNotAfter: Date?
    var certificateRenewAfter: Date?
    /// The device's name on the server (the last part of its `urn:neptone:device:` URI).
    var deviceName: String?
    var renewalAvailable: Bool?
    /// Profiles the server can produce, by kind (`GET /v1/me` `transcoding.profiles`); nil
    /// when the server doesn't transcode.
    var transcodingProfiles: [MediaKind: [AudioProfile]]?
    /// `opus-mp4`, `aac`… for lossy output.
    var lossyCodec: String?

    /// Whether the server offers this kind at all (a server without podcasts configured
    /// lacks the `podcast` feature). Unknown before the first `/me`: assume yes.
    func serves(_ kind: MediaKind) -> Bool {
        guard let features else { return true }
        return switch kind {
        case .music: features.contains("music")
        case .podcasts: features.contains("podcast") || features.contains("podcasts")
        case .audiobooks: features.contains("audiobooks") || features.contains("audiobook")
        }
    }

    /// Kinds that are both offered by the server and granted to this account.
    var availableKinds: Set<MediaKind> {
        Set(grants.map(\.kind)).filter(serves)
    }
}

enum AccountState: Hashable, Sendable {
    case signedOut
    case signedIn(ServerAccount)
    /// The server revoked this device. Local credentials and downloads have been erased.
    case revoked(serverName: String)
    /// The operator disabled the account. Nothing is erased; it may be re-enabled.
    case disabled(ServerAccount)
    /// The device certificate expired (or the server no longer accepts it): enroll again
    /// with a new code. The library and downloads stay usable.
    case needsReenrollment(ServerAccount)

    var account: ServerAccount? {
        if case .signedIn(let account) = self { return account }
        return nil
    }
}
