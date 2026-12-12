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
}

struct MediaItem: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let artwork: String
    var wideArtwork: String?
    let kind: MediaKind
    let duration: TimeInterval
    var chapters: [Chapter] = []
    var creator: String = ""
    var collectionTitle: String? = nil
    var number: Int = 0
    var releaseOrder: Int = 0
    var isNew: Bool = false
}

struct MusicPlaylist: Identifiable, Hashable {
    let id: String
    let title: String
    var items: [MediaItem]
}

struct Chapter: Identifiable, Hashable {
    let id: String
    let title: String
    let start: TimeInterval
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
