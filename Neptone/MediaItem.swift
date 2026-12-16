import Foundation

enum MediaKind: String, CaseIterable, Identifiable {
    case music
    case podcasts
    case audiobooks

    var id: Self { self }

    var title: String {
        switch self {
        case .music: "Music"
        case .podcasts: "Podcasts"
        case .audiobooks: "Audiobooks"
        }
    }

    var icon: String {
        switch self {
        case .music: "music.note"
        case .podcasts: "dot.radiowaves.left.and.right"
        case .audiobooks: "book"
        }
    }

    /// "song", "episode", "book".
    var itemNoun: String {
        switch self {
        case .music: "song"
        case .podcasts: "episode"
        case .audiobooks: "book"
        }
    }

    /// Spoken audio gets pitch-corrected speed control, skip intervals and chapter navigation.
    var isSpokenAudio: Bool { self != .music }
}

/// The flattened row model the existing screens were written against.
///
/// It is an adapter only: the source of truth is the per-kind domain models (`Track`,
/// `Episode`, `Book`) served by the repositories. Screens can move to the richer types one at
/// a time without the others noticing.
struct MediaItem: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let artwork: ArtworkRef
    var wideArtwork: ArtworkRef?
    let kind: MediaKind
    let duration: TimeInterval
    var chapters: [Chapter] = []
    var creator: String = ""
    var collectionTitle: String? = nil
    var number: Int = 0
    var releaseOrder: Int = 0
    var isNew: Bool = false
    var audioVersion: AudioVersion = ""
    /// A book's files, in order, on the book's timeline. A book with more than one plays as
    /// a sequence of tracks with one continuous position.
    var tracks: [BookTrack] = []
    /// Music only: the server ids behind `collectionTitle` and `creator`.
    var albumID: String?
    var artistID: String?
    var publicAudioURL: URL?
    var publicArtworkURL: URL?

    var ref: MediaRef { MediaRef(kind, id) }

    /// Plays (and downloads) as several files.
    var isMultiTrack: Bool { kind == .audiobooks && tracks.count > 1 }

    /// The track holding a book position, and the offset into it.
    func trackPosition(at position: TimeInterval) -> (index: Int, offset: TimeInterval)? {
        guard isMultiTrack else { return nil }
        let index = tracks.lastIndex { $0.start <= position + 0.000_5 } ?? 0
        let track = tracks[index]
        return (index, min(max(0, position - track.start), track.duration))
    }
}

extension MediaItem {
    static let placeholderArtwork = ArtworkRef(contentHash: "sha256:" + String(repeating: "0", count: 64))

    init(_ track: Track) {
        self.init(
            id: track.id,
            title: track.title,
            subtitle: [track.artistName, track.albumTitle].compactMap { $0 }.joined(separator: " · "),
            artwork: track.artwork ?? Self.placeholderArtwork,
            kind: .music,
            duration: track.duration,
            creator: track.artistName,
            collectionTitle: track.albumTitle,
            number: track.trackNumber,
            releaseOrder: track.releaseOrder,
            audioVersion: track.audioVersion,
            albumID: track.albumID,
            artistID: track.artistID
        )
    }

    init(_ episode: Episode) {
        self.init(
            id: episode.id,
            title: episode.title,
            subtitle: episode.number > 0 ? "\(episode.showTitle) · Episode \(episode.number)" : episode.showTitle,
            artwork: episode.artwork ?? Self.placeholderArtwork,
            kind: .podcasts,
            duration: episode.duration,
            creator: episode.showTitle,
            number: episode.number,
            releaseOrder: episode.publishedOrder,
            isNew: episode.isNew,
            audioVersion: episode.audioVersion
        )
    }

    init(_ book: Book) {
        let authors = book.authors.joined(separator: ", ")
        let narrators = book.narrators.joined(separator: ", ")
        self.init(
            id: book.id,
            title: book.title,
            subtitle: narrators.isEmpty ? authors : "\(authors) · Read by \(narrators)",
            artwork: book.artwork ?? Self.placeholderArtwork,
            wideArtwork: book.wideArtwork,
            kind: .audiobooks,
            duration: book.duration,
            chapters: book.chapters,
            creator: book.authors.first ?? "",
            collectionTitle: book.series?.title,
            number: book.series?.position ?? 0,
            releaseOrder: book.releaseOrder,
            isNew: book.isNew,
            audioVersion: book.audioVersion,
            tracks: book.tracks
        )
    }
}

struct MusicPlaylist: Identifiable, Hashable {
    let id: String
    let title: String
    var items: [MediaItem]
    /// The server revision: a playlist download is a snapshot of one revision.
    var revision: Revision? = nil
    /// Each item's index in the playlist's entries (tracks missing from the library are
    /// skipped in `items`, so the two can differ).
    var positions: [Int] = []
    /// Entries the server doesn't know yet: they can't be moved or removed until it does.
    var lockedPositions: Set<Int> = []

    func isLocked(row: Int) -> Bool {
        positions.indices.contains(row) && lockedPositions.contains(positions[row])
    }
}

func formatTime(_ value: TimeInterval) -> String {
    let seconds = Int(max(value, 0))
    let hours = seconds / 3600
    let minutes = seconds / 60 % 60
    let remainder = seconds % 60

    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, remainder)
    }
    return String(format: "%d:%02d", minutes, remainder)
}
