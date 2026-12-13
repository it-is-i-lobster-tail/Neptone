import SwiftUI

/// Songs waiting for a name: "New Playlist…" from a context menu or the Playlists screen.
struct NewPlaylistRequest: Identifiable {
    let id = UUID()
    var items: [MediaItem]
}

/// The "Add to Playlist" submenu for one song or an album's songs.
struct AddToPlaylistMenu: View {
    @Environment(AppRouter.self) private var router
    @Environment(ListeningSession.self) private var session

    let items: [MediaItem]

    var body: some View {
        let songs = items.filter { $0.kind == .music }
        Menu {
            Button {
                router.newPlaylist = NewPlaylistRequest(items: songs)
            } label: {
                Label("New Playlist…", systemImage: "plus")
            }
            if !session.playlists.isEmpty {
                Divider()
            }
            ForEach(session.playlists) { playlist in
                let containsAll = songs.allSatisfy { song in playlist.items.contains { $0.id == song.id } }
                Button {
                    session.libraryModel.add(songs, toPlaylist: playlist.id)
                } label: {
                    if containsAll {
                        Label(playlist.title, systemImage: "checkmark")
                    } else {
                        Text(playlist.title)
                    }
                }
                .disabled(containsAll)
                .accessibilityValue(containsAll ? (songs.count == 1 ? "Already added" : "All songs already added") : "")
            }
        } label: {
            Label("Add to Playlist", systemImage: "music.note.list")
        }
        .disabled(songs.isEmpty)
    }
}

extension View {
    /// Presents the new-playlist name prompt and playlist edit errors. Attached once at the
    /// root and once inside the player sheet; `isActive` picks the one on top.
    func playlistPrompts(isActive: Bool) -> some View {
        modifier(PlaylistPrompts(isActive: isActive))
    }
}

private struct PlaylistPrompts: ViewModifier {
    @Environment(AppRouter.self) private var router
    @Environment(ListeningSession.self) private var session
    @State private var name = ""

    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .alert("New Playlist", isPresented: newPlaylistShown) {
                TextField("Playlist name", text: $name)
                    .accessibilityIdentifier("playlist.newName")
                Button("Cancel", role: .cancel) {
                    router.newPlaylist = nil
                }
                Button("Create") {
                    let items = router.newPlaylist?.items ?? []
                    let chosen = name
                    router.newPlaylist = nil
                    Task { await session.libraryModel.createPlaylist(named: chosen, with: items) }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("playlist.create")
            } message: {
                let count = router.newPlaylist?.items.count ?? 0
                if count > 0 {
                    Text("Starts with \(countLabel(count, singular: "song")).")
                }
            }
            .alert("Couldn’t Change Playlist", isPresented: errorShown) {
                Button("OK", role: .cancel) { session.libraryModel.playlistEditError = nil }
            } message: {
                Text(session.libraryModel.playlistEditError ?? "")
            }
            .onChange(of: router.newPlaylist?.id) { name = "" }
    }

    private var newPlaylistShown: Binding<Bool> {
        Binding(
            get: { isActive && router.newPlaylist != nil },
            set: { if !$0 { router.newPlaylist = nil } }
        )
    }

    private var errorShown: Binding<Bool> {
        Binding(
            get: { isActive && !router.isEditingPlaylist && session.libraryModel.playlistEditError != nil },
            set: { if !$0 { session.libraryModel.playlistEditError = nil } }
        )
    }
}

/// The playlist screen's toolbar menu: edit (reorder, remove, rename) and delete.
struct PlaylistToolbarMenu: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var isEditing = false
    @State private var isConfirmingDelete = false

    let playlistID: Playlist.ID

    var body: some View {
        let title = session.playlists.first { $0.id == playlistID }?.title ?? "Playlist"
        Menu {
            Button {
                isEditing = true
            } label: {
                Label("Edit Playlist", systemImage: "pencil")
            }
            Button(role: .destructive) {
                isConfirmingDelete = true
            } label: {
                Label("Delete Playlist", systemImage: "trash")
            }
        } label: {
            Label("Playlist Options", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("playlist.options")
        .sheet(isPresented: $isEditing) {
            PlaylistEditorSheet(playlistID: playlistID)
        }
        .confirmationDialog("Delete \u{201C}\(title)\u{201D}?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) {
                session.libraryModel.deletePlaylist(playlistID)
                dismiss()
            }
            .accessibilityIdentifier("playlist.confirmDelete")
        } message: {
            Text("The playlist is removed from your server and every device. The songs stay in your library.")
        }
    }
}

/// Rename, drag to reorder and swipe (or tap −) to remove. Every change applies at once and
/// syncs in the background; conflicts with another device appear in Settings › Sync.
struct PlaylistEditorSheet: View {
    @Environment(ListeningSession.self) private var session
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var name = ""
    @State private var isConfirmingDelete = false

    let playlistID: Playlist.ID

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let playlist = session.playlists.first { $0.id == playlistID }

        NavigationStack {
            List {
                Section("Name") {
                    TextField("Playlist name", text: $name)
                        .submitLabel(.done)
                        .onSubmit(commitName)
                        .foregroundStyle(theme.foreground)
                        .accessibilityIdentifier("playlist.name")
                }
                .settingsRows(theme)

                Section {
                    if let playlist, !playlist.items.isEmpty {
                        ForEach(Array(playlist.items.enumerated()), id: \.offset) { row, item in
                            PlaylistEditorRow(item: item, isLocked: playlist.isLocked(row: row))
                                .moveDisabled(playlist.isLocked(row: row))
                                .deleteDisabled(playlist.isLocked(row: row))
                        }
                        .onMove { source, destination in
                            guard let from = source.first else { return }
                            session.libraryModel.movePlaylistRow(playlistID, from: from, to: destination)
                        }
                        .onDelete { rows in
                            session.libraryModel.removeFromPlaylist(playlistID, rows: rows)
                        }
                    } else {
                        Text("No songs yet. Add songs from their menus in your library.")
                            .foregroundStyle(theme.secondary)
                    }
                } header: {
                    Text("Songs")
                } footer: {
                    if playlist?.lockedPositions.isEmpty == false {
                        Text("Songs marked as syncing can be moved or removed once your server has them.")
                            .foregroundStyle(theme.secondary)
                    }
                }
                .settingsRows(theme)

                Section {
                    Button("Delete Playlist", role: .destructive) {
                        isConfirmingDelete = true
                    }
                    .accessibilityIdentifier("playlist.delete")
                }
                .settingsRows(theme)
            }
            .settingsForm(theme)
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Edit Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commitName()
                        dismiss()
                    }
                    .accessibilityIdentifier("playlist.done")
                }
            }
            .confirmationDialog("Delete \u{201C}\(playlist?.title ?? "Playlist")\u{201D}?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                Button("Delete Playlist", role: .destructive) {
                    session.libraryModel.deletePlaylist(playlistID)
                    dismiss()
                }
            } message: {
                Text("The playlist is removed from your server and every device. The songs stay in your library.")
            }
            .playlistEditorErrors()
        }
        .onAppear {
            name = playlist?.title ?? ""
            router.isEditingPlaylist = true
        }
        .onDisappear { router.isEditingPlaylist = false }
    }

    private func commitName() {
        session.libraryModel.renamePlaylist(playlistID, to: name)
    }
}

private struct PlaylistEditorRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: MediaItem
    let isLocked: Bool

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                MediaCover(artwork: item.artwork, radius: 6)
                    .frame(width: 36, height: 36)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.body)
                    .foregroundStyle(theme.foreground)
                Text(isLocked ? "\(item.creator) · Syncing" : item.creator)
                    .font(.caption)
                    .foregroundStyle(theme.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(isLocked ? "Can be moved or removed once your server has it." : "")
    }
}

private extension View {
    /// Errors inside the editor sheet (the root prompt is covered by the sheet).
    func playlistEditorErrors() -> some View {
        modifier(PlaylistEditorErrors())
    }
}

private struct PlaylistEditorErrors: ViewModifier {
    @Environment(ListeningSession.self) private var session

    func body(content: Content) -> some View {
        content.alert("Couldn’t Change Playlist", isPresented: Binding(
            get: { session.libraryModel.playlistEditError != nil },
            set: { if !$0 { session.libraryModel.playlistEditError = nil } }
        )) {
            Button("OK", role: .cancel) { session.libraryModel.playlistEditError = nil }
        } message: {
            Text(session.libraryModel.playlistEditError ?? "")
        }
    }
}

/// Reorder (drag) and remove (swipe or −) for Up Next and the playback queue.
struct MediaListEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let emptyMessage: String
    let items: () -> [MediaItem]
    let move: (IndexSet, Int) -> Void
    let delete: (IndexSet) -> Void

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let rows = items()
        NavigationStack {
            List {
                Section {
                    if rows.isEmpty {
                        Text(emptyMessage)
                            .foregroundStyle(theme.secondary)
                    } else {
                        ForEach(rows) { item in
                            MediaEditorRow(item: item)
                        }
                        .onMove(perform: move)
                        .onDelete(perform: delete)
                    }
                }
                .settingsRows(theme)
            }
            .settingsForm(theme)
            .environment(\.editMode, .constant(.active))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("listEditor.done")
                }
            }
        }
    }
}

private struct MediaEditorRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: MediaItem

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                MediaCover(artwork: item.artwork, radius: 6)
                    .frame(width: 36, height: 36)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .foregroundStyle(theme.foreground)
                Text(item.subtitle)
                    .font(.caption)
                    .foregroundStyle(theme.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
