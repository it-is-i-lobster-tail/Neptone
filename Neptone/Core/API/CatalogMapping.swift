import Foundation

// DTO → domain mappers, one per kind. Music, podcasts and audiobooks map from their own
// schemas into their own models; nothing here converts one kind into another.
//
// Wire units: integer milliseconds and RFC 3339 timestamps. Domain: seconds and Dates.

typealias Schemas = Components.Schemas

enum CatalogMapping {
    static func seconds(_ milliseconds: Int64) -> TimeInterval { TimeInterval(milliseconds) / 1_000 }
    static func milliseconds(_ seconds: TimeInterval) -> Int64 { Int64((max(0, seconds) * 1_000).rounded()) }

    /// Artwork hashes are bare lowercase SHA-256 on the wire, `sha256:<hex>` in the domain.
    static func artwork(_ hash: String?) -> ArtworkRef? {
        guard let hash, !hash.isEmpty else { return nil }
        return ArtworkRef(contentHash: "sha256:" + hash)
    }

    static func order(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }

    // MARK: Music

    static func artist(_ dto: Schemas.Artist) -> Artist {
        Artist(id: dto.id, name: dto.name, artwork: artwork(dto.artworkHash))
    }

    static func album(_ dto: Schemas.Album) -> Album {
        Album(
            id: dto.id, title: dto.title, artistID: dto.albumArtist.id, artistName: dto.albumArtist.name,
            artwork: artwork(dto.artworkHash), releaseOrder: order(dto.addedAt)
        )
    }

    static func track(_ dto: Schemas.MusicTrack) -> Track {
        let primary = dto.artists.first ?? dto.albumArtist
        return Track(
            id: dto.id, title: dto.title, artistID: primary.id,
            artistName: dto.artists.map(\.name).joined(separator: ", "),
            albumID: dto.album.id, albumTitle: dto.album.title,
            trackNumber: dto.trackNumber, discNumber: dto.discNumber,
            duration: seconds(dto.durationMs), audioVersion: dto.audioVersion,
            artwork: artwork(dto.artworkHash), releaseOrder: order(dto.addedAt),
            rating: dto.rating
        )
    }

    static func playlist(_ dto: Schemas.PlaylistSummary, entries: [Schemas.PlaylistEntry]?) -> Playlist {
        Playlist(
            id: dto.id, title: dto.name,
            trackIDs: entries?.map(\.trackId) ?? [],
            revision: dto.revision,
            entryIDs: entries?.map(\.entryId) ?? []
        )
    }

    static func playlist(_ dto: Schemas.Playlist) -> Playlist {
        Playlist(
            id: dto.id, title: dto.name, trackIDs: dto.entries.map(\.trackId),
            revision: dto.revision, entryIDs: dto.entries.map(\.entryId)
        )
    }

    // MARK: Podcasts

    static func show(_ dto: Schemas.Show) -> Show {
        Show(id: dto.id, title: dto.title, author: dto.publisher.isEmpty ? nil : dto.publisher, artwork: artwork(dto.artworkHash), isFollowed: dto.followed)
    }

    static func episode(_ dto: Schemas.Episode, showTitle: String) -> Episode {
        Episode(
            id: dto.id, showID: dto.showId, showTitle: showTitle, title: dto.title,
            number: 0, publishedOrder: publishedOrder(dto.publishedAt),
            duration: seconds(dto.durationMs),
            audioVersion: dto.editionId ?? "",
            artwork: artwork(dto.artworkHash),
            isNew: !dto.read && !dto.completed,
            editionID: dto.editionId,
            isAvailable: dto.availability == .available
        )
    }

    /// `published_at` is the feed's own RFC 3339 text (any offset, optional fractions) or empty.
    static func publishedOrder(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let withFractions = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let plain = Date.ISO8601FormatStyle()
        let date = (try? withFractions.parse(text)) ?? (try? plain.parse(text))
        return date.map(order) ?? 0
    }

    // MARK: Audiobooks

    /// The book's tracks and chapters make up its single listening timeline. A feed upsert
    /// from a current server carries the tracks in play order; otherwise `detail` (from
    /// `GET /books/{id}`) does. Unavailable tracks (no `index`) are left out of the timeline;
    /// `start_ms` places a track when the server gives it, else the running sum.
    static func book(_ dto: Schemas.Book, detail: Schemas.BookDetail?) -> Book {
        var start: TimeInterval = 0
        var tracks: [BookTrack] = []
        var chapters: [Chapter] = []
        let source = dto.tracks ?? detail?.tracks ?? []
        let playable = source.contains { $0.index != nil } ? source.filter { $0.index != nil && $0.available }.sorted { $0.index! < $1.index! } : source
        for (index, track) in playable.enumerated() {
            let duration = seconds(track.durationMs)
            if let startMs = track.startMs { start = seconds(startMs) }
            tracks.append(BookTrack(id: track.id, index: index, start: start, duration: duration, audioVersion: track.mediaRevision))
            for (chapterIndex, chapter) in track.chapters.enumerated() {
                chapters.append(Chapter(id: "\(track.id)-\(chapterIndex)", title: chapter.title, start: start + seconds(chapter.startMs)))
            }
            start += duration
        }
        return Book(
            id: dto.id, title: dto.title,
            authors: names(dto.author), narrators: names(dto.narrator),
            series: dto.series.isEmpty ? nil : BookSeries(title: dto.series, position: 0),
            artwork: artwork(dto.artworkHash), wideArtwork: nil,
            duration: start,
            audioVersion: ContentDigest.sha256(tracks.map(\.audioVersion).joined(separator: ",")),
            chapters: chapters, tracks: tracks, releaseOrder: 0, isNew: false,
            isAvailable: dto.available
        )
    }

    static func bookSummary(_ detail: Schemas.BookDetail) -> Schemas.Book {
        Schemas.Book(
            id: detail.id, libraryId: detail.libraryId, title: detail.title, author: detail.author,
            narrator: detail.narrator, series: detail.series, available: detail.available,
            artworkHash: detail.artworkHash, durationMs: detail.durationMs, trackCount: detail.trackCount
        )
    }

    private static func names(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: Listening state

    /// A book position is per track on the wire, a single timeline offset in the domain.
    static func bookProgress(_ dto: Schemas.BookProgress, book: Book?, bookID: Book.ID, updatedAt: Date) -> PlaybackProgress {
        let start = book?.tracks.first { $0.id == dto.trackId }?.start ?? 0
        return PlaybackProgress(
            ref: MediaRef(.audiobooks, bookID), position: start + seconds(dto.positionMs),
            isFinished: dto.completed, updatedAt: updatedAt, serverRevision: dto.revision
        )
    }

    /// A feed `book_progress` state (with the time of the write).
    static func bookProgress(_ dto: Schemas.BookProgressState, book: Book?) -> PlaybackProgress {
        let start = book?.tracks.first { $0.id == dto.trackId }?.start ?? 0
        return PlaybackProgress(
            ref: MediaRef(.audiobooks, dto.bookId), position: start + seconds(dto.positionMs),
            isFinished: dto.completed, updatedAt: dto.updatedAt, serverRevision: dto.revision
        )
    }

    static func episodeProgress(_ dto: Schemas.EpisodeProgressState) -> PlaybackProgress {
        PlaybackProgress(
            ref: MediaRef(.podcasts, dto.episodeId), position: seconds(dto.positionMs),
            isFinished: dto.completed, updatedAt: dto.updatedAt, serverRevision: dto.revision
        )
    }

    static func episodeProgress(_ dto: Schemas.EpisodeProgress, episodeID: Episode.ID, updatedAt: Date) -> PlaybackProgress {
        PlaybackProgress(
            ref: MediaRef(.podcasts, episodeID), position: seconds(dto.positionMs),
            isFinished: dto.completed, updatedAt: updatedAt, serverRevision: dto.revision
        )
    }

    // MARK: Kinds

    static func favoriteRef(kind: Schemas.FavouriteKind, id: String) -> MediaRef? {
        switch kind {
        case .musicTrack: MediaRef(.music, id)
        case .episode: MediaRef(.podcasts, id)
        case .book: MediaRef(.audiobooks, id)
        case .album, .artist, ._unknown: nil
        }
    }

    static func collectionFavorite(kind: Schemas.FavouriteKind, id: String) -> CollectionFavorite? {
        switch kind {
        case .album: CollectionFavorite(collection: .album, id: id)
        case .artist: CollectionFavorite(collection: .artist, id: id)
        case .musicTrack, .episode, .book, ._unknown: nil
        }
    }

    static func favouriteKind(_ ref: MediaRef) -> Schemas.FavouriteKind {
        switch ref.kind {
        case .music: .musicTrack
        case .podcasts: .episode
        case .audiobooks: .book
        }
    }

    static func entityType(_ kind: Schemas.SyncKind) -> EntityKey.EntityType? {
        switch kind {
        case .artist: .artist
        case .album: .album
        case .musicTrack: .track
        case .book: .book
        case .show: .show
        case .episode: .episode
        case .playlist: .playlist
        case .favourite: .favorite
        case .bookBookmark, .episodeBookmark: .bookmark
        case .bookProgress, .episodeProgress: .progress
        case .library, .genre, .episodeQueue, ._unknown: nil
        }
    }
}
