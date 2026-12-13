import SwiftUI

/// One bookmark, in the style of a chapter row: its note (or "Bookmark") and its time.
struct BookmarkRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let bookmark: BookmarkRecord
    var chapter: String?

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }
    private var title: String { bookmark.note.isEmpty ? "Bookmark" : bookmark.note }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))

        layout {
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: "bookmark.fill")
                    .foregroundStyle(theme.accent)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(theme.foreground)
                if let chapter {
                    Text(chapter)
                        .font(.caption)
                        .foregroundStyle(theme.secondary)
                }
                if !bookmark.isSynced {
                    Text("Syncing")
                        .font(.caption)
                        .foregroundStyle(theme.secondary)
                }
            }
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 2)
            }
            Text(formatTime(bookmark.position))
                .font(.caption.monospacedDigit())
                .foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .contentShape(.rect)
        .listeningSurface(radius: 14, theme: theme)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(formatTime(bookmark.position))\(chapter.map { ", \($0)" } ?? "")")
    }
}

/// A bookmark row with a delete button beside it; tapping the row jumps there.
struct BookmarkListRow: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme

    let bookmark: BookmarkRecord
    let item: MediaItem
    let jump: () -> Void

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        HStack(spacing: 8) {
            Button(action: jump) {
                BookmarkRow(bookmark: bookmark, chapter: item.chapters.last { $0.start <= bookmark.position }?.title)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Plays from here")

            Button {
                session.libraryModel.deleteBookmark(bookmark.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.secondary)
                    .frame(width: 44, height: 44)
                    .listeningSurface(radius: 22, theme: theme)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete bookmark \(bookmark.note.isEmpty ? formatTime(bookmark.position) : bookmark.note)")
        }
        .contextMenu {
            Button(role: .destructive) {
                session.libraryModel.deleteBookmark(bookmark.id)
            } label: {
                Label("Delete Bookmark", systemImage: "trash")
            }
        }
    }
}

/// The detail screen's bookmarks for a book or episode.
struct BookmarksSection: View {
    @Environment(ListeningSession.self) private var session

    let item: MediaItem
    let play: (TimeInterval) -> Void

    var body: some View {
        let marks = session.libraryModel.bookmarks(for: item.ref)
        if !marks.isEmpty {
            SectionTitle("Bookmarks")
            VStack(spacing: 8) {
                ForEach(marks) { mark in
                    BookmarkListRow(bookmark: mark, item: item) { play(mark.position) }
                }
            }
            .accessibilityIdentifier("detail.bookmarks")
        }
    }
}

/// Now Playing › Bookmarks: add one at the current position (with an optional note), and
/// jump to or delete the ones already made.
struct BookmarksPanelContent: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @FocusState private var isNoteFocused: Bool

    let item: MediaItem

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let position = session.position

        VStack(alignment: .leading, spacing: 10) {
            TextField("Note", text: $note, axis: .vertical)
                .lineLimit(1...4)
                .focused($isNoteFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 48)
                .listeningSurface(radius: 14, theme: theme)
                .accessibilityLabel("Bookmark note, optional")
                .accessibilityIdentifier("bookmarks.note")

            ListeningActionButton("Add Bookmark at \(formatTime(position))", icon: "bookmark") {
                session.libraryModel.addBookmark(item.ref, at: position, note: note)
                note = ""
                isNoteFocused = false
            }
            .accessibilityIdentifier("bookmarks.add")
        }
        .padding(.bottom, 8)

        let marks = session.libraryModel.bookmarks(for: item.ref)
        SectionTitle("Saved")
            .accessibilityAddTraits(.isHeader)
        if marks.isEmpty {
            ListeningEmptyState("No bookmarks yet", systemImage: "bookmark", message: "Bookmarks sync to your server and your other devices.")
        } else {
            ForEach(marks) { mark in
                BookmarkListRow(bookmark: mark, item: item) {
                    session.seek(to: mark.position)
                    dismiss()
                }
            }
        }
    }
}

/// Context menu for an episode or book: Up Next, played state, finishing, download.
struct SpokenItemActions: View {
    @Environment(ListeningSession.self) private var session

    let item: MediaItem

    var body: some View {
        if item.kind == .podcasts {
            Button {
                session.queueEpisode(item, next: true)
            } label: {
                Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .disabled(session.currentItem?.id == item.id)

            if session.isInUpNext(item) {
                Button {
                    session.removeFromUpNext(item)
                } label: {
                    Label("Remove from Up Next", systemImage: "minus.circle")
                }
            } else {
                Button {
                    session.queueEpisode(item, next: false)
                } label: {
                    Label("Add to Up Next", systemImage: "text.badge.plus")
                }
                .disabled(session.currentItem?.id == item.id)
            }

            if item.isNew {
                Button {
                    session.libraryModel.setPlayed(item, true)
                } label: {
                    Label("Mark as Played", systemImage: "checkmark.circle")
                }
            } else {
                Button {
                    session.libraryModel.setPlayed(item, false)
                } label: {
                    Label("Mark as Unplayed", systemImage: "circle")
                }
            }
        }

        if session.isInProgress(item) {
            Button {
                session.markFinished(item)
            } label: {
                Label("Mark as Finished", systemImage: "flag.checkered")
            }
        }

        DownloadMenuButton(item: item)
    }
}
