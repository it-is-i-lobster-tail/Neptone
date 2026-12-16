import SwiftUI
#if DEBUG
import MediaPlayer
#endif

struct NowPlayingScreen: View {
    @Environment(ListeningSession.self) private var session
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var panel: PlayerPanel?

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                header

                if let item = session.currentItem {
                    MediaCover(item: item, radius: 24)
                        .frame(maxWidth: 329)
                        .frame(maxWidth: .infinity)

                    metadata(for: item)
                    timeline(for: item)
                    transport

                    if item.kind == .music {
                        TrackRatingControl(item: item)
                    }

                    if item.kind.isSpokenAudio {
                        spokenControls(for: item)
                    }

                    if let chapter = session.currentChapter {
                        chaptersButton(chapter)
                    }

                    if item.kind.isSpokenAudio && !item.ref.isPublicPodcast {
                        bookmarksButton(for: item)
                    }
                } else {
                    ListeningEmptyState(
                        "Nothing is playing",
                        systemImage: "headphones",
                        message: "Choose something to listen to from Music, Podcasts, Audiobooks, or Neptune."
                    )
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 540)
            .frame(maxWidth: .infinity)
        }
        .background(theme.background.ignoresSafeArea())
        .sheet(item: $panel) { selection in
            PlayerPanelScreen(panel: selection)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                router.dismissPlayer()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 46, height: 46)
                    .foregroundStyle(theme.foreground)
                    .listeningSurface(radius: 23, theme: theme)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Now Playing")
            .accessibilityIdentifier("player.close")

            Text("Now Playing")
                .font(.headline)
                .foregroundStyle(theme.foreground)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            Button {
                panel = .queue
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 46, height: 46)
                    .foregroundStyle(theme.foreground)
                    .listeningSurface(radius: 23, theme: theme)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback queue")
            .accessibilityIdentifier("player.queue")
        }
    }

    private func metadata(for item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title)
                .font(.system(.largeTitle, design: .serif, weight: .bold))
                .foregroundStyle(theme.foreground)
                .accessibilityAddTraits(.isHeader)
            if item.ref.isPublicPodcast {
                Text(item.subtitle).font(.body).foregroundStyle(theme.secondary)
            } else {
                MediaByline(item: item).font(.body)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func timeline(for item: MediaItem) -> some View {
        let elapsed = Text(formatTime(session.position)).fixedSize()
        let remaining = Text("−\(formatTime(max(0, item.duration - session.position)))").fixedSize()

        return VStack(spacing: 5) {
            Slider(
                value: Binding(get: { session.position }, set: { session.seek(to: $0) }),
                in: 0...max(item.duration, 1)
            )
            .tint(theme.accent)
            .disabled(item.duration <= 0)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(formatTime(session.position)) of \(formatTime(item.duration))")
            .accessibilityIdentifier("player.position")

            ViewThatFits(in: .horizontal) {
                HStack {
                    elapsed
                    Spacer(minLength: 12)
                    remaining
                }
                VStack(alignment: .leading, spacing: 2) {
                    elapsed
                    remaining
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(theme.secondary)
            .accessibilityHidden(true)
        }
    }

    #if DEBUG
    // The UI runner lives in another process. Read back the system center,
    // not the session snapshot, so a missing publication fails the live test.
    private static let verifyNowPlaying = ProcessInfo.processInfo.arguments.contains("--verify-now-playing")
    private var publishedPlayback: String {
        guard Self.verifyNowPlaying, let info = MPNowPlayingInfoCenter.default().nowPlayingInfo,
              let title = info[MPMediaItemPropertyTitle] as? String,
              let artist = info[MPMediaItemPropertyArtist] as? String,
              let rate = info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber else { return "" }
        return [title, artist, rate.doubleValue > 0 ? "playing" : "paused"].joined(separator: " • ")
    }
    #endif

    private var transport: some View {
        HStack(spacing: 5) {
            PlayerTransportButton(icon: "backward.end.fill", label: "Previous item") {
                session.playPrevious()
            }

            PlayerTransportButton(icon: "gobackward.15", label: "Back 15 seconds") {
                session.skip(by: -15)
            }

            Button {
                session.togglePlayback()
            } label: {
                Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(theme.onAccent)
                    .frame(width: 72, height: 72)
                    .background(theme.accent, in: .circle)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("player.playPause")
            #if DEBUG
            .accessibilityValue(Text(verbatim: publishedPlayback), isEnabled: Self.verifyNowPlaying)
            #endif
            .padding(.horizontal, 2)

            PlayerTransportButton(icon: "goforward.30", label: "Forward 30 seconds") {
                session.skip(by: 30)
            }

            PlayerTransportButton(icon: "forward.end.fill", label: "Next item") {
                session.playNext()
            }
            .disabled(session.queue.isEmpty)
            .opacity(session.queue.isEmpty ? 0.45 : 1)
        }
        .frame(maxWidth: .infinity)
    }

    /// Speed and sleep timer, for podcasts and audiobooks.
    private func spokenControls(for item: MediaItem) -> some View {
        HStack(spacing: 10) {
            Menu {
                Picker("Playback Speed", selection: Binding(get: { session.playbackRate }, set: { session.setPlaybackRate($0) })) {
                    ForEach(PlaybackRate.presets, id: \.self) { rate in
                        Text(PlaybackRate.title(rate)).tag(rate)
                    }
                }
            } label: {
                PlayerOptionLabel(icon: "gauge.with.dots.needle.67percent", title: "Speed", value: PlaybackRate.title(session.playbackRate))
            }
            .accessibilityLabel("Playback speed")
            .accessibilityValue(PlaybackRate.title(session.playbackRate))
            .accessibilityIdentifier("player.speed")

            Menu {
                Button("Off") { session.setSleepTimer(nil) }
                ForEach(SleepTimer.minuteChoices, id: \.self) { minutes in
                    Button(SleepTimer.minutes(minutes).title) { session.setSleepTimer(.minutes(minutes)) }
                }
                if !item.chapters.isEmpty {
                    Button(SleepTimer.endOfChapter.title) { session.setSleepTimer(.endOfChapter) }
                }
                Button(item.kind == .audiobooks ? "End of Book" : SleepTimer.endOfItem.title) { session.setSleepTimer(.endOfItem) }
            } label: {
                PlayerOptionLabel(icon: session.sleepTimer == nil ? "moon.zzz" : "moon.zzz.fill", title: "Sleep", value: sleepTimerValue(for: item))
            }
            .accessibilityLabel("Sleep timer")
            .accessibilityValue(sleepTimerValue(for: item))
            .accessibilityIdentifier("player.sleepTimer")
        }
    }

    private func sleepTimerValue(for item: MediaItem) -> String {
        switch session.sleepTimer {
        case nil: "Off"
        case .minutes:
            "\(max(1, Int(((session.sleepRemaining ?? 0) / 60).rounded(.up)))) min"
        case .endOfChapter: "End of chapter"
        case .endOfItem: item.kind == .audiobooks ? "End of book" : "End of episode"
        }
    }

    private func bookmarksButton(for item: MediaItem) -> some View {
        let count = session.libraryModel.bookmarks(for: item.ref).count
        return Button {
            panel = .bookmarks
        } label: {
            HStack(spacing: 11) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: count > 0 ? "bookmark.fill" : "bookmark")
                        .font(.title3)
                        .foregroundStyle(theme.icon)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bookmarks")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.foreground)
                    Text(count == 0 ? "Add one here" : countLabel(count, singular: "bookmark"))
                        .font(.subheadline)
                        .foregroundStyle(theme.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.icon)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .contentShape(.rect)
            .listeningSurface(radius: 15, theme: theme)
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("player.bookmarks")
    }

    private func chaptersButton(_ chapter: Chapter) -> some View {
        Button {
            panel = .chapters
        } label: {
            HStack(spacing: 11) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.title3)
                        .foregroundStyle(theme.icon)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chapters")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(chapter.title)
                        .font(.subheadline)
                        .foregroundStyle(theme.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.icon)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .contentShape(.rect)
            .listeningSurface(radius: 15, theme: theme)
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("player.chapters")
    }
}

/// A compact option pill in the style of the chapters button.
private struct PlayerOptionLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: String
    let title: String
    let value: String

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(theme.icon)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.foreground)
                Text(value)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(theme.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 52)
        .contentShape(.rect)
        .listeningSurface(radius: 15, theme: theme)
    }
}

private struct PlayerTransportButton: View {
    @Environment(\.colorScheme) private var colorScheme

    let icon: String
    let label: String
    let action: () -> Void

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 44, height: 52)
                .foregroundStyle(theme.foreground)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private enum PlayerPanel: String, Identifiable {
    case queue
    case chapters
    case bookmarks

    var id: Self { self }
    var title: String {
        switch self {
        case .queue: "Playback queue"
        case .chapters: "Chapters"
        case .bookmarks: "Bookmarks"
        }
    }
}

private struct PlayerPanelScreen: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var isEditingQueue = false

    let panel: PlayerPanel

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }
    private var queueTitle: String { session.currentItem?.kind == .podcasts ? "Up Next" : "Playing Next" }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    switch panel {
                    case .queue:
                        queueContent
                    case .chapters:
                        chapterContent
                    case .bookmarks:
                        if let item = session.currentItem {
                            BookmarksPanelContent(item: item)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(theme.background.ignoresSafeArea())
            .navigationTitle(panel.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if panel == .queue, !session.queue.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Edit") { isEditingQueue = true }
                            .tint(theme.accent)
                            .accessibilityLabel("Edit \(queueTitle)")
                            .accessibilityIdentifier("queue.edit")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .tint(theme.accent)
                }
            }
            .sheet(isPresented: $isEditingQueue) {
                MediaListEditorSheet(
                    title: queueTitle,
                    emptyMessage: "Nothing is queued.",
                    items: { session.queue },
                    move: { session.moveQueue(from: $0, to: $1) },
                    delete: { session.removeFromQueue(at: $0) }
                )
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var queueContent: some View {
        if let item = session.currentItem {
            SectionTitle("Now playing")
                .accessibilityAddTraits(.isHeader)
            MediaRow(item: item, trailingIcon: nil)
                .padding(.bottom, 6)
        }

        SectionTitle("Up next")
            .accessibilityAddTraits(.isHeader)

        if session.queue.isEmpty {
            ListeningEmptyState("Your queue is empty", systemImage: "music.note.list")
        } else {
            ForEach(session.queue) { item in
                HStack(spacing: 8) {
                    Button {
                        session.playQueued(item)
                        dismiss()
                    } label: {
                        MediaRow(item: item, trailingIcon: "play.fill")
                    }
                    .buttonStyle(.plain)

                    Button {
                        session.removeFromQueue(item)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.secondary)
                            .frame(width: 44, height: 44)
                            .listeningSurface(radius: 22, theme: theme)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(item.title) from queue")
                }
            }
        }
    }

    @ViewBuilder
    private var chapterContent: some View {
        if let item = session.currentItem, !item.chapters.isEmpty {
            ForEach(item.chapters) { chapter in
                Button {
                    session.selectChapter(chapter)
                    dismiss()
                } label: {
                    ChapterRow(chapter: chapter, isCurrent: session.currentChapter?.id == chapter.id)
                }
                .buttonStyle(.plain)
            }
        } else {
            ListeningEmptyState("No chapters available", systemImage: "bookmark")
        }
    }
}

/// Favourite and 1–5 star rating for the playing song. Tapping the current rating clears it.
private struct TrackRatingControl: View {
    @Environment(ListeningSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme

    let item: MediaItem

    var body: some View {
        let theme = NeptoneTheme(colorScheme)
        let rating = session.libraryModel.rating(for: item) ?? 0
        let isFavorite = session.libraryModel.isFavorite(item)

        HStack(spacing: 4) {
            Button {
                session.libraryModel.toggleFavorite(item)
            } label: {
                Image(systemName: isFavorite ? "heart.fill" : "heart")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isFavorite ? theme.accent : theme.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFavorite ? "Remove from Favourites" : "Favourite")
            .accessibilityAddTraits(isFavorite ? .isSelected : [])
            .accessibilityIdentifier("player.favorite")

            Spacer(minLength: 8)

            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { star in
                    Button {
                        session.libraryModel.setRating(item, stars: star == rating ? nil : star)
                    } label: {
                        Image(systemName: star <= rating ? "star.fill" : "star")
                            .font(.title3)
                            .foregroundStyle(star <= rating ? theme.accent : theme.secondary)
                            .frame(minWidth: 40, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Rating")
            .accessibilityValue(rating == 0 ? "Not rated" : "\(rating) of 5 stars")
            .accessibilityHint("Swipe up or down to change")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: session.libraryModel.setRating(item, stars: min(5, rating + 1))
                case .decrement: session.libraryModel.setRating(item, stars: rating <= 1 ? nil : rating - 1)
                @unknown default: break
                }
            }
            .accessibilityIdentifier("player.rating")
        }
        .padding(.horizontal, 8)
        // Six symbols across the narrowest iPhone: the largest sizes would overflow it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}
