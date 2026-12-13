import SwiftUI

struct AudiobookResumeSection: View {
    @Environment(ListeningSession.self) private var session
    @Environment(AppRouter.self) private var router
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let book: MediaItem
    let source: LibraryCollection
    let upcomingBooks: [MediaItem]

    private var theme: NeptoneTheme { NeptoneTheme(colorScheme) }
    private var isCurrent: Bool { session.currentItem?.id == book.id }
    private var isPlaying: Bool { isCurrent && session.isPlaying }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Continue Listening")

            VStack(alignment: .leading, spacing: 10) {
                bookDetails

                ProgressView(value: session.progress(for: book))
                    .tint(theme.accent)
                    .accessibilityLabel("Book progress")

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        remainingTime.fixedSize()
                        Spacer(minLength: 0)
                        playbackButton.fixedSize()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        remainingTime
                        playbackButton
                    }
                }
            }
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 18)
                    .fill(LinearGradient(
                        colors: [theme.accent.opacity(0.12), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
            }
            .listeningSurface(radius: 18, theme: theme)
        }
    }

    private var bookDetails: some View {
        let coverSize: CGFloat = 72
        let coverSpacing: CGFloat = 12
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: coverSpacing))

        return VStack(alignment: .leading, spacing: 4) {
            NavigationLink(value: LibraryRoute.item(book.id, source)) {
                layout {
                    MediaCover(artwork: book.artwork, radius: 9)
                        .frame(width: coverSize, height: coverSize)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.title)
                            .font(.system(.headline, design: .serif, weight: .bold))
                            .foregroundStyle(theme.foreground)

                        if let chapter = session.chapter(for: book), let index = book.chapters.firstIndex(of: chapter) {
                            Text("Chapter \(index + 1) · \(chapter.title)")
                                .font(.subheadline)
                                .foregroundStyle(theme.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if !dynamicTypeSize.isAccessibilitySize {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.icon)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens book details")

            MediaBylineLink(creatorFor: book)
                .font(.subheadline)
                .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : coverSize + coverSpacing)
        }
    }

    private var remainingTime: some View {
        let remaining = Duration.seconds(max(0, book.duration - session.position(for: book)))
        let time = remaining.formatted(.units(
            allowed: [.hours, .minutes, .seconds],
            width: .abbreviated,
            maximumUnitCount: 2
        ))

        return Text("\(time) left")
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(theme.secondary)
    }

    private var playbackButton: some View {
        Button {
            if isPlaying {
                router.openPlayer()
            } else if isCurrent {
                session.play(book)
            } else {
                session.play(book, queue: upcomingBooks)
            }
        } label: {
            Label(isPlaying ? "Now Playing" : "Resume", systemImage: isPlaying ? "headphones" : "play.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.onAccent)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(theme.accent, in: .capsule)
        }
        .buttonStyle(.plain)
    }
}
