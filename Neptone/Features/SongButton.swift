import SwiftUI

struct SongButton<Content: View>: View {
    @Environment(ListeningSession.self) private var session

    let item: MediaItem
    var queueKind: MediaKind? = nil
    let collection: () -> [MediaItem]
    @ViewBuilder let label: (Bool) -> Content

    private var isPlaying: Bool { session.currentItem?.id == item.id && session.isPlaying }

    var body: some View {
        Button {
            let remaining = collection().drop { $0.id != item.id }.dropFirst()
            session.playSong(item, queue: Array(remaining), queueKind: queueKind)
        } label: {
            label(isPlaying)
        }
        .buttonStyle(.plain)
        .accessibilityValue(isPlaying ? "Playing" : "")
        .contextMenu {
            SongActions(item: item)
        }
    }
}

private struct SongActions: View {
    @Environment(AppRouter.self) private var router
    @Environment(ListeningSession.self) private var session
    @AppStorage("showMusic") private var showMusic = true

    let item: MediaItem

    var body: some View {
        Button {
            session.queueSong(item, next: true)
        } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .disabled(!session.canQueueSong(item))

        Button {
            session.queueSong(item, next: false)
        } label: {
            Label("Add to Queue", systemImage: "text.badge.plus")
        }
        .disabled(!session.canQueueSong(item))

        Menu {
            ForEach(session.playlists) { playlist in
                let containsSong = playlist.items.contains { $0.id == item.id }

                Button {
                    session.add(item, toPlaylist: playlist.id)
                } label: {
                    if containsSong {
                        Label(playlist.title, systemImage: "checkmark")
                    } else {
                        Text(playlist.title)
                    }
                }
                .disabled(containsSong)
            }
        } label: {
            Label("Add to Playlist", systemImage: "music.note.list")
        }
        .disabled(session.playlists.isEmpty)

        DownloadMenuButton(item: item)

        Button {
            router.openMusicLibrary(.index(.artist(item.creator)), isMusicTabVisible: showMusic)
        } label: {
            Label("Go to Artist", systemImage: "music.mic")
        }
        .disabled(item.creator.isEmpty)

        if let album = item.collectionTitle {
            Button {
                router.openMusicLibrary(
                    .collection(.album(artist: item.creator, title: album)),
                    isMusicTabVisible: showMusic
                )
            } label: {
                Label("Go to Album", systemImage: "square.stack")
            }
        }
    }
}
