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

    var ref: MediaRef { MediaRef(.music, id) }
}

struct Playlist: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var trackIDs: [Track.ID]
    /// Server revision used for conditional writes; nil until the server has seen it.
    var revision: Int?
}

// MARK: Podcasts

struct Show: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var author: String?
    var artwork: ArtworkRef?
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

    var ref: MediaRef { MediaRef(.audiobooks, id) }
}

// MARK: Listening state

struct PlaybackProgress: Hashable, Sendable, Codable {
    var ref: MediaRef
    var position: TimeInterval
    var isFinished: Bool
    var updatedAt: Date
    /// Revision of the server record this position was based on; nil if never synced.
    var serverRevision: Int?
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
}

enum AccountState: Hashable, Sendable {
    case signedOut
    case signedIn(ServerAccount)
    /// The server revoked this device. Local credentials and downloads have been erased.
    case revoked(serverName: String)
    /// The device certificate expired (it cannot renew). Downloads stay, subject to the
    /// offline window; signing in again with a new code restores access.
    case expired(ServerAccount)

    var account: ServerAccount? {
        if case .signedIn(let account) = self { return account }
        return nil
    }
}
