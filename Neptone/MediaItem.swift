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

    var ref: MediaRef { MediaRef(kind, id) }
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
            audioVersion: track.audioVersion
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
            audioVersion: book.audioVersion
        )
    }
}

struct MusicPlaylist: Identifiable, Hashable {
    let id: String
    let title: String
    var items: [MediaItem]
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
