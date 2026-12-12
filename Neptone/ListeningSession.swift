import Foundation
import Observation

@MainActor
@Observable
final class ListeningSession {
    let library: [MediaItem]
    let neptuneUnavailable: Bool
    private(set) var currentItem: MediaItem?
    private(set) var isPlaying = false
    private(set) var queue: [MediaItem] = []
    private(set) var playlists: [MusicPlaylist]
    private(set) var recentChannels: [String]

    private var positions: [String: TimeInterval]
    private var recentAudiobooks: [MediaItem]
    private var history: [MediaItem] = []
    private var restrictedQueueKind: MediaKind?
    private let showPlayer: () -> Void

    init(
        isLibraryEmpty: Bool = false,
        neptuneUnavailable: Bool = false,
        showPlayer: @escaping () -> Void = {}
    ) {
        library = isLibraryEmpty ? [] : MockLibrary.items
        playlists = isLibraryEmpty ? [] : MockLibrary.playlists
        recentChannels = isLibraryEmpty ? [] : MockLibrary.recentChannels
        recentAudiobooks = isLibraryEmpty ? [] : [MockLibrary.nightOrchard]
        self.neptuneUnavailable = neptuneUnavailable
        self.showPlayer = showPlayer
        positions = isLibraryEmpty ? [:] : [
            MockLibrary.nightOrchard.id: MockLibrary.nightOrchardResumePosition
        ]
    }

    var isLibraryEmpty: Bool { library.isEmpty }

    var audiobookToResume: MediaItem? {
        recentAudiobooks.first { position(for: $0) < $0.duration }
    }

    var position: TimeInterval {
        guard let currentItem else { return 0 }
        return position(for: currentItem)
    }

    var currentChapter: Chapter? {
        guard let currentItem else { return nil }
        return chapter(for: currentItem)
    }

    func chapter(for item: MediaItem) -> Chapter? {
        item.chapters.last { $0.start <= position(for: item) }
    }

    func progress(for item: MediaItem) -> Double {
        guard item.duration > 0 else { return 0 }
        return position(for: item) / item.duration
    }

    func position(for item: MediaItem) -> TimeInterval {
        positions[item.id, default: 0]
    }

    func play(_ item: MediaItem, queue upcomingItems: [MediaItem]? = nil, queueKind: MediaKind? = nil) {
        startPlayback(item, queue: upcomingItems, queueKind: queueKind)
        showPlayer()
    }

    func playSong(_ item: MediaItem, queue upcomingItems: [MediaItem], queueKind: MediaKind? = nil) {
        guard item.kind == .music else { return }
        startPlayback(item, queue: upcomingItems, queueKind: queueKind)
    }

    private func startPlayback(_ item: MediaItem, queue upcomingItems: [MediaItem]?, queueKind: MediaKind?) {
        if let upcomingItems {
            restrictedQueueKind = queueKind
            var seen = Set([item.id])
            queue = upcomingItems.filter {
                (queueKind == nil || $0.kind == queueKind) && seen.insert($0.id).inserted
            }
        } else if let currentItem, currentItem.id != item.id {
            restrictedQueueKind = nil
            queue.removeAll()
        } else {
            removeFromQueue(item)
        }
        if upcomingItems != nil || currentItem?.id != item.id {
            history.removeAll()
        }

        start(item, at: resumePosition(for: item))
    }

    func togglePlayback() {
        guard let currentItem else {
            playNext()
            return
        }
        if isPlaying {
            isPlaying = false
        } else {
            start(currentItem, at: resumePosition(for: currentItem))
        }
    }

    func seek(to time: TimeInterval) {
        guard let currentItem, time.isFinite else { return }
        positions[currentItem.id] = min(max(0, time), currentItem.duration)
    }

    func skip(by interval: TimeInterval) {
        seek(to: position + interval)
    }

    func playNext() {
        guard let next = queue.first else { return }
        playQueued(next)
    }

    func playPrevious() {
        guard let previous = history.popLast() else {
            seek(to: 0)
            return
        }
        if let currentItem {
            removeFromQueue(currentItem)
            queue.insert(currentItem, at: 0)
        }
        start(previous, at: 0)
    }

    func playQueued(_ item: MediaItem) {
        guard queue.contains(where: { $0.id == item.id }) else { return }
        removeFromQueue(item)
        if let currentItem {
            history.append(currentItem)
        }
        start(item, at: item.kind == .audiobooks ? resumePosition(for: item) : 0)
    }

    func selectChapter(_ chapter: Chapter) {
        guard currentItem?.chapters.contains(chapter) == true else { return }
        seek(to: chapter.start)
    }

    func canEnqueue(_ item: MediaItem) -> Bool {
        allowsQueueing(item) && !queue.contains { $0.id == item.id }
    }

    func enqueue(_ item: MediaItem) {
        guard canEnqueue(item) else { return }
        queue.append(item)
    }

    func canQueueSong(_ item: MediaItem) -> Bool {
        item.kind == .music && allowsQueueing(item)
    }

    func queueSong(_ item: MediaItem, next: Bool) {
        guard canQueueSong(item) else { return }
        removeFromQueue(item)
        if next {
            queue.insert(item, at: 0)
        } else {
            queue.append(item)
        }
    }

    func add(_ item: MediaItem, toPlaylist id: String) {
        guard item.kind == .music,
              let index = playlists.firstIndex(where: { $0.id == id }),
              !playlists[index].items.contains(where: { $0.id == item.id }) else { return }
        playlists[index].items.append(item)
    }

    func removeFromQueue(_ item: MediaItem) {
        queue.removeAll { $0.id == item.id }
    }

    // Advances only while Neptone is active. All progress belongs to this mock session.
    func advance(by interval: TimeInterval) {
        guard isPlaying, let currentItem else { return }
        seek(to: position + interval)
        guard position >= currentItem.duration else { return }

        if queue.isEmpty {
            isPlaying = false
        } else {
            playNext()
        }
    }

    private func allowsQueueing(_ item: MediaItem) -> Bool {
        (restrictedQueueKind == nil || restrictedQueueKind == item.kind) && currentItem?.id != item.id
    }

    private func resumePosition(for item: MediaItem) -> TimeInterval {
        let saved = position(for: item)
        return saved < item.duration ? saved : 0
    }

    private func start(_ item: MediaItem, at time: TimeInterval) {
        currentItem = item
        positions[item.id] = time
        isPlaying = true
        if item.kind == .podcasts, !item.creator.isEmpty, recentChannels.first != item.creator {
            recentChannels.removeAll { $0 == item.creator }
            recentChannels.insert(item.creator, at: 0)
        }
        if item.kind == .audiobooks, recentAudiobooks.first?.id != item.id,
           library.contains(where: { $0.id == item.id }) {
            recentAudiobooks.removeAll { $0.id == item.id }
            recentAudiobooks.insert(item, at: 0)
        }
    }
}
