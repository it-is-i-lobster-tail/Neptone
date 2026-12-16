#if DEBUG
import CryptoKit
import Foundation
import HTTPTypes
import OpenAPIRuntime

/// A stateful in-memory NeptoneD for tests and the `--fake-server` UI test configuration.
///
/// It speaks the contract's wire format through `AuthenticatedHTTP`, so the generated client,
/// `LiveRemoteAPI`, the sync engine and the store run exactly as they do against a real
/// server. Modelled behaviour: revisions and ETags, `If-Match` / `If-None-Match` (412, 428),
/// idempotency (replay, 422 on reuse), the change feed with snapshot paging, cursor expiry
/// (410) and grant-removal tombstones, `403 device_denied` / `account_disabled`, an expired
/// certificate, the server `Date`, representations, and server-prepared downloads with ranged
/// file fetches, confirm and staleness. Like the current server, the change feed carries the
/// music catalog and library grants only; everything else comes from the list routes.
actor FakeNeptoneServer: AuthenticatedHTTP {
    typealias JSON = [String: Any]

    // MARK: Knobs

    var now = Date(timeIntervalSince1970: 1_797_000_000)
    var deviceDenied = false
    var accountDisabled = false
    var certificateExpired = false
    var unreachable = false
    /// Like NeptoneD since 5da5016, the feed carries books, shows, episodes and the spoken
    /// state kinds; false models an older server (music only), whose clients fall back to
    /// the list routes.
    let spokenInFeed: Bool
    /// Polls of `GET /me/downloads/{id}` before a transcoded file becomes ready.
    var transcodePolls = 1
    /// Every request, as `METHOD /v1/path?query`.
    private(set) var requests: [String] = []

    func set(deviceDenied: Bool? = nil, accountDisabled: Bool? = nil, certificateExpired: Bool? = nil, unreachable: Bool? = nil) {
        if let deviceDenied { self.deviceDenied = deviceDenied }
        if let accountDisabled { self.accountDisabled = accountDisabled }
        if let certificateExpired { self.certificateExpired = certificateExpired }
        if let unreachable { self.unreachable = unreachable }
    }

    func advance(_ seconds: TimeInterval) { now += seconds }
    func setTranscodePolls(_ polls: Int) { transcodePolls = polls }
    /// The server can't produce this file (its other files are fine).
    func failDownloadFile(itemID: String) { failedFiles.insert(itemID) }
    private var failedFiles: Set<String> = []
    func clearRequests() { requests.removeAll() }

    // MARK: State

    private struct Library { var id: String; var kind: String }
    private struct Item { var library: String; var json: JSON }
    private struct Change { var seq: Int; var json: JSON }
    private struct Stored { var fingerprint: String; var status: Int; var body: Data; var headers: HTTPFields }
    private struct DownloadJob {
        var id: String
        var kind: String
        var itemID: String
        var profile: String
        var revision: String
        var polls = 0
        var stale = false
        var confirmed: Date?
        var confirmedFiles: Set<String> = []
        var files: [(fileID: String, itemID: String, kind: String, mediaVersion: String)]
        var created: Date
    }

    private var libraries: [String: Library] = [:]
    private var granted: Set<String> = []
    private var artists: [String: Item] = [:]
    private var albums: [String: Item] = [:]
    private var tracks: [String: Item] = [:]
    private var books: [String: Item] = [:]
    private var shows: [String: Item] = [:]
    private var episodes: [String: Item] = [:]
    private var audio: [String: Data] = [:]
    /// Every write is mirrored into the feed (current servers carry playlists and favourites).
    private var playlists: [String: JSON] = [:] {
        didSet { logPlaylistChanges(from: oldValue) }
    }
    private var playlistOrder: [String] = []
    private var favourites: [(kind: String, id: String, at: Date)] = [] {
        didSet { logFavouriteChanges(from: oldValue) }
    }
    private var bookProgress: [String: JSON] = [:]
    private var bookmarks: [String: (kind: String, json: JSON)] = [:]
    private var episodeQueue: (ids: [String], revision: String)?
    private var musicQueue: JSON?
    private var bookmarkOrder: [String] = []
    private var episodeProgress: [String: JSON] = [:]
    private var episodeState: [String: (read: Bool, completed: Bool)] = [:]
    private var follows: Set<String> = []
    private var ratings: [String: Int] = [:]
    private var plays: Set<String> = []
    private var changes: [Change] = []
    private var seq = 0
    private var cursorFloor = 0
    private var idempotency: [String: Stored] = [:]
    private var downloads: [String: DownloadJob] = [:]
    private var counter = 0
    nonisolated let deviceID = "d0000000000000000000000000000001"

    private var needsSeed: Bool

    /// The default catalog is added on first use (actor initialisers can't call into the actor).
    init(seed: Bool = true, spokenInFeed: Bool = true) {
        needsSeed = seed
        self.spokenInFeed = spokenInFeed
    }

    private func ensureSeeded() {
        guard needsSeed else { return }
        needsSeed = false
        seedCatalog()
    }

    // MARK: Seed

    static let artistID = id(0xA1)
    static let albumID = id(0xB1)
    static let trackIDs = [id(0xC1), id(0xC2), id(0xC3)]
    static let bookID = id(0xD1)
    static let bookTrackID = id(0xD2)
    static let longBookID = id(0xD3)
    /// Three files of 10 s; "Crossing" runs from 6 s in the first file to 4 s into the second,
    /// "Middle" from there through the whole third file.
    static let threeFileBookID = id(0xD6)
    static let threeFileTrackIDs = [id(0xD7), id(0xD8), id(0xD9)]
    static let showID = id(0xE1)
    static let episodeIDs = [id(0xE2), id(0xE3)]
    static let artworkHash = String(repeating: "ab", count: 32)

    static func id(_ n: Int) -> String { String(format: "%032x", n) }

    private func seedCatalog() {
        grant(Library(id: "music-main", kind: "music"))
        grant(Library(id: "books-main", kind: "audiobook"))
        grant(Library(id: "podcasts", kind: "podcast"))
        putArtist(Self.artistID, name: "Fake Artist", library: "music-main")
        putAlbum(Self.albumID, title: "Fake Album", artistID: Self.artistID, library: "music-main", tracks: 3)
        for (i, id) in Self.trackIDs.enumerated() {
            putTrack(id, title: ["Opening Tone", "Second Tone", "Closing Tone"][i], number: i + 1, library: "music-main")
        }
        putBook(Self.bookID, title: "Fake Book", library: "books-main", tracks: [(Self.bookTrackID, 120_000, [("Chapter One", 0, 60_000), ("Chapter Two", 60_000, 120_000)])])
        putBook(Self.longBookID, title: "Two File Book", library: "books-main", tracks: [(Self.id(0xD4), 60_000, []), (Self.id(0xD5), 60_000, [])])
        putBook(Self.threeFileBookID, title: "Three File Book", library: "books-main", tracks: [
            (Self.threeFileTrackIDs[0], 10_000, [("Opening", 0, 6_000), ("Crossing", 6_000, 10_000)]),
            (Self.threeFileTrackIDs[1], 10_000, [("Middle", 4_000, 10_000)]),
            (Self.threeFileTrackIDs[2], 10_000, []),
        ])
        putShow(Self.showID, title: "Fake Show", library: "podcasts")
        putEpisode(Self.episodeIDs[0], title: "Episode One", published: "2026-12-01T12:00:00Z")
        putEpisode(Self.episodeIDs[1], title: "Episode Two", published: "2026-12-08T12:00:00Z")
    }

    private func nextRevision() -> String {
        counter += 1
        return String(format: "%032x", 0xF000_0000 + counter)
    }

    private func nextID() -> String {
        counter += 1
        return String(format: "%032x", 0x1_0000_0000 + counter)
    }

    private func timestamp(_ date: Date? = nil) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date ?? now)
    }

    private func grant(_ library: Library) {
        libraries[library.id] = library
        granted.insert(library.id)
        log(["op": "upsert", "kind": "library", "id": library.id, "reason": "access_granted", "library": libraryJSON(library)])
    }

    private func libraryJSON(_ library: Library) -> JSON {
        ["library_id": library.id, "name": library.id, "media": [library.kind]]
    }

    private func log(_ change: JSON) {
        seq += 1
        changes.append(Change(seq: seq, json: change))
    }

    private func logPlaylistChanges(from old: [String: JSON]) {
        guard spokenInFeed else { return }
        for (id, playlist) in playlists where (old[id]?["revision"] as? String) != (playlist["revision"] as? String) {
            log(["op": "upsert", "kind": "playlist", "id": id, "reason": "changed", "item": ["kind": "playlist", "playlist": playlistSummary(playlist)]])
        }
        for id in old.keys where playlists[id] == nil {
            log(["op": "delete", "kind": "playlist", "id": id, "reason": "deleted"])
        }
    }

    private func logFavouriteChanges(from old: [(kind: String, id: String, at: Date)]) {
        guard spokenInFeed else { return }
        let before = Set(old.map { "\($0.kind):\($0.id)" })
        let after = Set(favourites.map { "\($0.kind):\($0.id)" })
        for favourite in favourites where !before.contains("\(favourite.kind):\(favourite.id)") {
            log(["op": "upsert", "kind": "favourite", "id": "\(favourite.kind):\(favourite.id)", "reason": "changed", "favourite": favouriteJSON(favourite)])
        }
        for key in before.subtracting(after) {
            log(["op": "delete", "kind": "favourite", "id": key, "reason": "deleted"])
        }
    }

    private func favouriteJSON(_ favourite: (kind: String, id: String, at: Date)) -> JSON {
        ["kind": favourite.kind, "id": favourite.id, "favourited_at": timestamp(favourite.at)]
    }

    private func catalogChange(kind: String, id: String, item: JSON, reason: String = "changed") {
        let wrapperKey = kind == "music_track" ? "track" : kind
        log(["op": "upsert", "kind": kind, "id": id, "reason": reason, "item": ["kind": kind, wrapperKey: item]])
    }

    private func putArtist(_ id: String, name: String, library: String) {
        let json: JSON = ["id": id, "name": name, "sort_name": name, "musicbrainz_artist_id": NSNull(), "artwork_hash": NSNull(), "album_count": 1, "track_count": 3, "favourite": false]
        artists[id] = Item(library: library, json: json)
        catalogChange(kind: "artist", id: id, item: json, reason: "access_granted")
    }

    private func putAlbum(_ id: String, title: String, artistID: String, library: String, tracks: Int) {
        let json: JSON = [
            "id": id, "library_id": library, "title": title, "sort_title": title,
            "album_artist": ["id": artistID, "name": artists[artistID]?.json["name"] ?? ""],
            "compilation": false, "year": 2026, "original_year": NSNull(), "genres": ["Test"], "disc_count": 1,
            "track_count": tracks, "duration_ms": tracks * 30_000,
            "replaygain": ["gain_db": NSNull(), "peak": NSNull()],
            "musicbrainz": ["release_id": NSNull(), "release_group_id": NSNull()],
            "artwork_hash": Self.artworkHash, "added_at": timestamp(), "favourite": false, "rating": NSNull(),
        ]
        albums[id] = Item(library: library, json: json)
        catalogChange(kind: "album", id: id, item: json, reason: "access_granted")
    }

    /// Adds or replaces a music track (and logs the change).
    func putTrack(_ id: String, title: String, number: Int, library: String = "music-main", reason: String = "access_granted") {
        ensureSeeded()
        let bytes = Self.audioBytes(seed: id, count: 48_000 + number * 1_000)
        audio[id] = bytes
        let json: JSON = [
            "id": id, "audio_version": Self.sha256(bytes), "library_id": library, "title": title,
            "artists": [["id": Self.artistID, "name": "Fake Artist"]],
            "album": ["id": Self.albumID, "title": "Fake Album"],
            "album_artist": ["id": Self.artistID, "name": "Fake Artist"],
            "compilation": false, "disc_number": 1, "track_number": number, "year": 2026, "genres": ["Test"],
            "duration_ms": 30_000, "codec": "mp3", "bitrate_kbps": 128, "sample_rate_hz": 44_100, "bit_depth": NSNull(),
            "channels": 2, "lossless": false,
            "replaygain": ["track_gain_db": NSNull(), "track_peak": NSNull(), "album_gain_db": NSNull(), "album_peak": NSNull()],
            "musicbrainz": ["recording_id": NSNull(), "track_id": NSNull(), "release_id": NSNull(), "artist_ids": []],
            "artwork_hash": Self.artworkHash, "available": true, "added_at": timestamp(), "favourite": false, "rating": NSNull(),
        ]
        tracks[id] = Item(library: library, json: json)
        catalogChange(kind: "music_track", id: id, item: json, reason: reason)
    }

    /// Changes a track's title on the server (a `changed` upsert in the feed).
    func renameTrack(_ id: String, to title: String) {
        ensureSeeded()
        guard var item = tracks[id] else { return }
        item.json["title"] = title
        tracks[id] = item
        catalogChange(kind: "music_track", id: id, item: item.json)
    }

    private func putBook(_ id: String, title: String, library: String, tracks: [(String, Int, [(String, Int, Int)])]) {
        var trackJSON: [JSON] = []
        var start = 0
        for (index, (trackID, duration, chapters)) in tracks.enumerated() {
            let bytes = Self.audioBytes(seed: trackID, count: 40_000)
            audio[trackID] = bytes
            trackJSON.append([
                "id": trackID, "index": index, "start_ms": start, "codec": "mp3", "duration_ms": duration, "media_revision": Self.sha256(bytes), "available": true,
                "chapters": chapters.map { ["title": $0.0, "start_ms": $0.1, "end_ms": $0.2] },
            ])
            start += duration
        }
        let summary: JSON = [
            "id": id, "library_id": library, "title": title, "author": "Fake Author", "narrator": "Fake Narrator", "series": "", "available": true,
            "artwork_hash": Self.artworkHash, "duration_ms": start, "track_count": tracks.count,
        ]
        var detail = summary
        detail["tracks"] = trackJSON
        books[id] = Item(library: library, json: detail)
        spokenChange(kind: "book", id: id, item: detail, reason: "access_granted")
    }

    /// A spoken-kind change, in the feed only when the server carries those kinds.
    private func spokenChange(kind: String, id: String, item: JSON, reason: String = "changed") {
        guard spokenInFeed else { return }
        log(["op": "upsert", "kind": kind, "id": id, "reason": reason, "item": ["kind": kind, kind: item]])
    }

    private func bookProgressState(_ id: String) -> JSON? {
        bookProgress[id].map { $0.merging(["book_id": id]) { a, _ in a } }
    }

    private func episodeProgressState(_ id: String) -> JSON? {
        episodeProgress[id].map { $0.merging(["episode_id": id]) { a, _ in a } }
    }

    private func putShow(_ id: String, title: String, library: String) {
        let json: JSON = ["id": id, "library_id": library, "title": title, "publisher": "Fake Publisher", "followed": false, "refreshed_unix": Int(now.timeIntervalSince1970), "artwork_hash": Self.artworkHash]
        shows[id] = Item(library: library, json: json)
        spokenChange(kind: "show", id: id, item: json, reason: "access_granted")
    }

    /// Publishes an episode of the fake show.
    func putEpisode(_ id: String, title: String, published: String) {
        ensureSeeded()
        let bytes = Self.audioBytes(seed: id, count: 36_000)
        audio[id] = bytes
        let json: JSON = [
            "id": id, "show_id": Self.showID, "title": title, "notes": "", "published_at": published,
            "edition_id": String(Self.sha256(bytes).prefix(32)), "duration_ms": 30_000, "availability": "available",
            "read": false, "pin": false, "completed": false, "queued": false, "previously_published": false,
            "artwork_hash": NSNull(),
        ]
        episodes[id] = Item(library: "podcasts", json: json)
        spokenChange(kind: "episode", id: id, item: episodeJSON(json))
    }

    /// Removes a library grant: everything in it disappears, with `access_revoked` tombstones
    /// in the feed for the music it held.
    func revokeLibrary(_ libraryID: String) {
        ensureSeeded()
        guard granted.remove(libraryID) != nil else { return }
        for (id, item) in tracks where item.library == libraryID {
            log(["op": "delete", "kind": "music_track", "id": id, "reason": "access_revoked"])
        }
        for (id, item) in albums where item.library == libraryID {
            log(["op": "delete", "kind": "album", "id": id, "reason": "access_revoked"])
        }
        for (id, item) in artists where item.library == libraryID {
            log(["op": "delete", "kind": "artist", "id": id, "reason": "access_revoked"])
        }
        if spokenInFeed {
            for (id, item) in books where item.library == libraryID {
                log(["op": "delete", "kind": "book", "id": id, "reason": "access_revoked"])
            }
            for (id, item) in episodes where item.library == libraryID {
                log(["op": "delete", "kind": "episode", "id": id, "reason": "access_revoked"])
            }
            for (id, item) in shows where item.library == libraryID {
                log(["op": "delete", "kind": "show", "id": id, "reason": "access_revoked"])
            }
        }
        // Favourites of items in the library leave the feed with it (they come back on regrant).
        let tables: [String: [String: Item]] = ["music_track": tracks, "album": albums, "artist": artists, "book": books, "episode": episodes]
        for favourite in favourites where tables[favourite.kind]?[favourite.id]?.library == libraryID {
            log(["op": "delete", "kind": "favourite", "id": "\(favourite.kind):\(favourite.id)", "reason": "access_revoked"])
        }
        log(["op": "delete", "kind": "library", "id": libraryID, "reason": "access_revoked"])
    }

    /// Forgets change history: cursors older than now answer `410 cursor_expired`.
    func expireCursors() { ensureSeeded(); cursorFloor = seq }

    /// Marks downloads of an item stale (its source changed).
    func markDownloadsStale(itemID: String) {
        ensureSeeded()
        for (id, var job) in downloads where job.itemID == itemID || job.files.contains(where: { $0.itemID == itemID }) {
            job.stale = true
            job.revision = nextRevision()
            downloads[id] = job
        }
    }

    /// Replaces the audio of a track (new `audio_version`), as a retag or re-encode would.
    func replaceAudio(_ id: String) {
        ensureSeeded()
        guard var item = tracks[id] else { return }
        let bytes = Self.audioBytes(seed: id + "-v2", count: 50_000)
        audio[id] = bytes
        item.json["audio_version"] = Self.sha256(bytes)
        tracks[id] = item
        catalogChange(kind: "music_track", id: id, item: item.json)
        markDownloadsStale(itemID: id)
    }

    struct SavedPosition: Hashable, Sendable {
        var trackID: String?
        var positionMs: Int
        var revision: String
    }

    struct PlaylistState: Hashable, Sendable {
        var name: String
        var revision: String
        var trackIDs: [String]
    }

    private static func position(_ json: JSON?) -> SavedPosition? {
        guard let json else { return nil }
        return SavedPosition(trackID: json["track_id"] as? String, positionMs: json["position_ms"] as? Int ?? 0, revision: json["revision"] as? String ?? "")
    }

    func savedBookProgress(_ bookID: String) -> SavedPosition? { ensureSeeded(); return Self.position(bookProgress[bookID]) }
    func savedEpisodeProgress(_ episodeID: String) -> SavedPosition? { ensureSeeded(); return Self.position(episodeProgress[episodeID]) }
    func playlistIDs() -> [String] { ensureSeeded(); return playlistOrder }
    func playlist(_ id: String) -> PlaylistState? {
        ensureSeeded()
        guard let playlist = playlists[id] else { return nil }
        let entries = playlist["entries"] as? [JSON] ?? []
        return PlaylistState(name: playlist["name"] as? String ?? "", revision: playlist["revision"] as? String ?? "", trackIDs: entries.compactMap { $0["track_id"] as? String })
    }
    /// The episode queue as another device (or this one) wrote it: a new revision, in the feed.
    func setEpisodeQueue(_ ids: [String]) {
        ensureSeeded()
        episodeQueue = (ids, nextRevision())
        if spokenInFeed {
            log(["op": "upsert", "kind": "episode_queue", "id": "queue", "reason": "changed", "item": ["kind": "episode_queue", "episode_queue": episodeQueueState()]])
        }
    }

    func rating(kind: String, id: String) -> Int? { ratings["\(kind):\(id)"] }

    func favouriteKeys() -> Set<String> { Set(favourites.map { "\($0.kind):\($0.id)" }) }

    /// Unfinished books, as `GET /me/continue` lists them.
    func continueBookIDs() -> [String] {
        ensureSeeded()
        return bookProgress.filter { $0.value["completed"] as? Bool != true }.keys.sorted()
    }

    func episodeQueueIDs() -> [String] { ensureSeeded(); return episodeQueue?.ids ?? [] }
    func musicQueueTrackIDs() -> [String] { ensureSeeded(); return musicQueue?["track_ids"] as? [String] ?? [] }

    private func episodeQueueState() -> JSON {
        ["episode_ids": episodeQueue?.ids ?? [], "revision": episodeQueue?.revision ?? "0", "updated_at": timestamp()]
    }

    /// `If-Match` the current revision, or `If-None-Match: *` before the first write.
    private func queuePrecondition(_ headers: HTTPFields, revision: String?) -> Reply? {
        if let ifMatch = headers[.ifMatch] {
            return ifMatch == "\"\(revision ?? "")\"" ? nil : problemReply(412, "stale_revision")
        }
        if headers[.ifNoneMatch] == "*" {
            return revision == nil ? nil : problemReply(412, "stale_revision")
        }
        return problemReply(428, "precondition_required")
    }

    /// Bookmark ids with their labels, in creation order.
    func bookmarkLabels() -> [String: String] {
        ensureSeeded()
        return bookmarks.mapValues { $0.json["label"] as? String ?? "" }
    }

    /// A bookmark made on another device.
    @discardableResult
    func addBookmark(bookID: String, trackID: String, positionMs: Int, label: String) -> String {
        ensureSeeded()
        let id = nextID()
        let revision = bookTracks(bookID).first { $0["id"] as? String == trackID }?["media_revision"] as? String ?? ""
        let mark: JSON = ["id": id, "book_id": bookID, "track_id": trackID, "position_ms": positionMs, "media_revision": revision, "label": label, "completed": false]
        bookmarks[id] = ("book_bookmark", mark)
        bookmarkOrder.append(id)
        if spokenInFeed { log(["op": "upsert", "kind": "book_bookmark", "id": id, "reason": "changed", "item": ["kind": "book_bookmark", "book_bookmark": mark]]) }
        return id
    }

    func favouriteRefs() -> [String] { ensureSeeded(); return favourites.map { "\($0.kind):\($0.id)" } }
    /// Favourites an item from another device.
    func addFavourite(kind: String, id: String) {
        ensureSeeded()
        if !favourites.contains(where: { $0.kind == kind && $0.id == id }) { favourites.append((kind, id, now)) }
    }
    func isFollowing(_ showID: String) -> Bool { ensureSeeded(); return follows.contains(showID) }
    func isRead(_ episodeID: String) -> Bool { ensureSeeded(); return episodeState[episodeID]?.read ?? false }
    func confirmedDownloads() -> [String] { ensureSeeded(); return downloads.values.filter { $0.confirmed != nil }.map(\.itemID) }
    /// Item ids (book tracks, album or playlist tracks) of every confirmed file.
    func confirmedFiles() -> Set<String> {
        ensureSeeded()
        return Set(downloads.values.flatMap { job in job.files.filter { job.confirmedFiles.contains($0.fileID) }.map(\.itemID) })
    }
    /// `kind:item` of each download request still on the server.
    func downloadRequests() -> [String] { ensureSeeded(); return downloads.values.map { "\($0.kind):\($0.itemID)" }.sorted() }
    func downloadCount() -> Int { ensureSeeded(); return downloads.count }
    /// `GET /me/downloads` calls so far.
    private(set) var listDownloadCalls = 0
    func audioBytes(_ id: String) -> Data? { ensureSeeded(); return audio[id] }

    /// Saves a position as another device would.
    func setBookProgress(_ bookID: String, trackID: String, positionMs: Int) {
        ensureSeeded()
        guard let track = bookTracks(bookID).first(where: { $0["id"] as? String == trackID }) else { return }
        bookProgress[bookID] = ["track_id": trackID, "position_ms": positionMs, "media_revision": track["media_revision"] ?? "", "completed": false, "revision": nextRevision(), "updated_at": timestamp()]
        if let state = bookProgressState(bookID) { spokenChange(kind: "book_progress", id: bookID, item: state) }
    }

    /// Follows a show as another device would.
    func follow(_ showID: String) {
        ensureSeeded()
        follows.insert(showID)
        if let show = shows[showID] { spokenChange(kind: "show", id: showID, item: showJSON(show.json)) }
    }

    /// Creates a playlist as another device would.
    @discardableResult
    func createPlaylist(name: String, trackIDs: [String]) -> String {
        ensureSeeded()
        let id = nextID()
        playlists[id] = ["id": id, "name": name, "description": "", "revision": nextRevision(), "created_at": timestamp(), "updated_at": timestamp(), "entries": trackIDs.map(entry)]
        playlistOrder.append(id)
        return id
    }

    /// Renames a playlist as another device would (new revision).
    func renamePlaylist(_ id: String, to name: String) {
        ensureSeeded()
        guard var playlist = playlists[id] else { return }
        playlist["name"] = name
        playlist["revision"] = nextRevision()
        playlists[id] = playlist
    }

    /// Replaces a playlist's tracks as another device would (new revision).
    func setPlaylistTracks(_ id: String, _ trackIDs: [String]) {
        ensureSeeded()
        guard var playlist = playlists[id] else { return }
        playlist["entries"] = trackIDs.map(entry)
        playlist["revision"] = nextRevision()
        playlists[id] = playlist
    }

    /// Deletes a playlist as another device would.
    func deletePlaylist(_ id: String) {
        ensureSeeded()
        playlists[id] = nil
        playlistOrder.removeAll { $0 == id }
    }

    /// Unfavourites an item from another device.
    func removeFavourite(kind: String, id: String) {
        ensureSeeded()
        favourites.removeAll { $0.kind == kind && $0.id == id }
    }

    private func entry(_ trackID: String) -> JSON {
        ["entry_id": nextID(), "track_id": trackID, "added_at": timestamp(), "available": tracks[trackID] != nil]
    }

    private func bookTracks(_ bookID: String) -> [JSON] {
        books[bookID]?.json["tracks"] as? [JSON] ?? []
    }

    private func visible(_ item: Item) -> Bool { granted.contains(item.library) }

    // MARK: Transport

    func send(_ request: HTTPRequest, body: HTTPBody?) async throws -> AuthenticatedHTTPResponse {
        ensureSeeded()
        guard !unreachable else { throw AuthenticatedHTTPError.network("unreachable") }
        guard !certificateExpired else { throw AuthenticatedHTTPError.certificateExpired }
        let path = request.path ?? "/"
        requests.append("\(request.method.rawValue) \(path)")
        if deviceDenied { return problem(403, "device_denied") }
        if accountDisabled { return problem(403, "account_disabled") }
        let data: Data = if let body { try await Data(collecting: body, upTo: 1_024 * 1_024) } else { Data() }
        let components = URLComponents(string: path)
        let segments = (components?.path ?? path).split(separator: "/").map(String.init)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        guard segments.first == "v1" else { return problem(404, "not_found") }
        let route = Array(segments.dropFirst())
        let headers = request.headerFields

        // Idempotent writes replay their first response; reuse with a different request is 422.
        let isWrite = request.method != .get && request.method != .head
        let key = headers[HTTPField.Name("Idempotency-Key")!]
        let fingerprint = "\(request.method.rawValue) \(path) \(Self.sha256(data))"
        if isWrite, let key, let stored = idempotency[key] {
            guard stored.fingerprint == fingerprint else { return problem(422, "idempotency_key_reused") }
            var replay = stored.headers
            replay[HTTPField.Name("Idempotency-Replayed")!] = "true"
            return respond(stored.status, stored.body, replay)
        }
        let response = handle(request.method, route, query: query, headers: headers, body: data)
        if isWrite, let key, response.status < 500 {
            idempotency[key] = Stored(fingerprint: fingerprint, status: response.status, body: response.body, headers: response.headers)
        }
        return respond(response.status, response.body, response.headers)
    }

    private struct Reply {
        var status: Int
        var body = Data()
        var headers = HTTPFields()
    }

    private func respond(_ status: Int, _ body: Data, _ headers: HTTPFields) -> AuthenticatedHTTPResponse {
        var fields = headers
        fields[.date] = Self.httpDate(now)
        fields[HTTPField.Name("X-Request-ID")!] = nextID()
        return AuthenticatedHTTPResponse(
            response: HTTPResponse(status: .init(code: status), headerFields: fields),
            body: body.isEmpty ? nil : HTTPBody(body)
        )
    }

    private func problem(_ status: Int, _ code: String) -> AuthenticatedHTTPResponse {
        let reply = problemReply(status, code)
        return respond(reply.status, reply.body, reply.headers)
    }

    private func problemReply(_ status: Int, _ code: String, retryAfter: Int? = nil) -> Reply {
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        if let retryAfter { headers[.retryAfter] = String(retryAfter) }
        let body = try! JSONSerialization.data(withJSONObject: ["code": code, "request_id": nextID()])
        return Reply(status: status, body: body, headers: headers)
    }

    private func json(_ object: Any, status: Int = 200, etag: String? = nil) -> Reply {
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        if let etag { headers[.eTag] = "\"\(etag)\"" }
        let body = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Reply(status: status, body: body, headers: headers)
    }

    private func encoded<T: Encodable>(_ value: T, status: Int = 200, etag: String? = nil) -> Reply {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        if let etag { headers[.eTag] = "\"\(etag)\"" }
        return Reply(status: status, body: (try? encoder.encode(value)) ?? Data(), headers: headers)
    }

    private func handle(_ method: HTTPRequest.Method, _ route: [String], query: [String: String], headers: HTTPFields, body: Data) -> Reply {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? JSON ?? [:]
        if method == .get, Self.match(route, ["me"]) != nil {
            return me()
        }
        if method == .get, Self.match(route, ["sync"]) != nil {
            return sync(query)
        }
        if method == .get, Self.match(route, ["books"]) != nil {
            return json(["books": books.values.filter(visible).map { $0.json.filter { $0.key != "tracks" } }.sorted(by: byID), "next_cursor": ""])
        }
        if method == .get, let captures = Self.match(route, ["books", "*"]) {
            let id = captures[0]
            guard let item = books[id], visible(item) else { return problemReply(404, "not_found") }
            return json(item.json)
        }
        if method == .get, let captures = Self.match(route, ["books", "*", "representations"]) {
            let id = captures[0]
            return bookRepresentations(id)
        }
        if method == .get, Self.match(route, ["shows"]) != nil {
            return json(["shows": shows.values.filter(visible).map { show in
                var json = show.json
                json["followed"] = follows.contains(json["id"] as? String ?? "")
                return json
            }.sorted(by: byID), "next_cursor": ""])
        }
        if method == .get, let captures = Self.match(route, ["shows", "*"]) {
            let id = captures[0]
            guard let item = shows[id], visible(item) else { return problemReply(404, "not_found") }
            return json(item.json)
        }
        if method == .get, let captures = Self.match(route, ["shows", "*", "episodes"]) {
            let id = captures[0]
            guard let show = shows[id], visible(show) else { return problemReply(404, "not_found") }
            let list = episodes.values.filter { $0.json["show_id"] as? String == id }.map { episodeJSON($0.json) }
            return json(["episodes": list.sorted { ($0["published_at"] as? String ?? "") > ($1["published_at"] as? String ?? "") }, "next_cursor": ""])
        }
        if method == .get, let captures = Self.match(route, ["episodes", "*", "representations"]) {
            let id = captures[0]
            return episodeRepresentations(id)
        }
        if method == .get, let captures = Self.match(route, ["music", "tracks", "*", "representations"]) {
            let id = captures[0]
            return trackRepresentations(id)
        }
        if method == .get, Self.match(route, ["me", "continue"]) != nil {
            return continueListening()
        }
        if method == .get, Self.match(route, ["me", "home"]) != nil {
            return home()
        }
        if method == .get, Self.match(route, ["search"]) != nil {
            return search(query["q"] ?? "", kinds: query["kinds"])
        }
        if method == .get, let captures = Self.match(route, ["artwork", "*"]) {
            let hash = captures[0]
            return artwork(hash, size: query["size"])
        }
        if method == .get, let captures = Self.match(route, ["me", "progress", "*"]) {
            let id = captures[0]
            guard let progress = bookProgress[id] else { return problemReply(404, "not_found") }
            return json(progress.filter { $0.key != "updated_at" }, etag: progress["revision"] as? String)
        }
        if method == .put, let captures = Self.match(route, ["me", "progress", "*"]) {
            let id = captures[0]
            return putBookProgress(id, object, headers)
        }
        if method == .get, let captures = Self.match(route, ["me", "episodes", "*", "progress"]) {
            let id = captures[0]
            guard let progress = episodeProgress[id] else { return problemReply(404, "not_found") }
            return json(progress.filter { $0.key != "updated_at" }, etag: progress["revision"] as? String)
        }
        if method == .put, let captures = Self.match(route, ["me", "episodes", "*", "progress"]) {
            let id = captures[0]
            return putEpisodeProgress(id, object, headers)
        }
        if method == .get, Self.match(route, ["me", "inbox"]) != nil {
            let list = episodes.values.filter { item in
                visible(item) && follows.contains(item.json["show_id"] as? String ?? "") && !(episodeState[item.json["id"] as? String ?? ""]?.read ?? false)
            }.map { episodeJSON($0.json) }
            return json(["episodes": list.sorted { ($0["published_at"] as? String ?? "") > ($1["published_at"] as? String ?? "") }, "next_cursor": ""])
        }
        if method == .patch, let captures = Self.match(route, ["me", "episodes", "*"]) {
            let id = captures[0]
            var state = episodeState[id] ?? (false, false)
            if let read = object["read"] as? Bool { state.read = read }
            if let completed = object["completed"] as? Bool { state.completed = completed }
            episodeState[id] = state
            if let episode = episodes[id] { spokenChange(kind: "episode", id: id, item: episodeJSON(episode.json)) }
            return Reply(status: 204)
        }
        if method == .put, let captures = Self.match(route, ["me", "follows", "*"]) {
            let id = captures[0]
            follows.insert(id)
            if let show = shows[id] { spokenChange(kind: "show", id: id, item: showJSON(show.json)) }
            return Reply(status: 204)
        }
        if method == .delete, let captures = Self.match(route, ["me", "follows", "*"]) {
            let id = captures[0]
            follows.remove(id)
            if let show = shows[id] { spokenChange(kind: "show", id: id, item: showJSON(show.json)) }
            return Reply(status: 204)
        }
        if method == .get, Self.match(route, ["me", "favourites"]) != nil {
            return listFavourites()
        }
        if method == .put, let captures = Self.match(route, ["me", "favourites", "*", "*"]) {
            let kind = captures[0]
            let id = captures[1]
            if !favourites.contains(where: { $0.kind == kind && $0.id == id }) { favourites.append((kind, id, now)) }
            return Reply(status: 204)
        }
        if method == .delete, let captures = Self.match(route, ["me", "favourites", "*", "*"]) {
            let kind = captures[0]
            let id = captures[1]
            favourites.removeAll { $0.kind == kind && $0.id == id }
            return Reply(status: 204)
        }
        if method == .put, let captures = Self.match(route, ["me", "ratings", "*", "*"]) {
            let kind = captures[0]
            let id = captures[1]
            let rating = object["rating"] as? Int
            ratings["\(kind):\(id)"] = rating
            return json(["kind": kind, "id": id, "rating": rating.map { $0 as Any } ?? NSNull(), "rated_at": rating == nil ? NSNull() as Any : timestamp() as Any])
        }
        if method == .post, Self.match(route, ["me", "plays"]) != nil {
            let items = object["plays"] as? [JSON] ?? []
            var accepted = 0
            var duplicates = 0
            for play in items {
                if plays.insert(play["play_id"] as? String ?? UUID().uuidString).inserted { accepted += 1 } else { duplicates += 1 }
            }
            return json(["accepted": accepted, "duplicates": duplicates, "rejected": []])
        }
        if Self.match(route, ["me", "queue"]) != nil {
            if method == .get { return json(episodeQueueState(), etag: episodeQueue?.revision) }
            if method == .put {
                if let failure = queuePrecondition(headers, revision: episodeQueue?.revision) { return failure }
                setEpisodeQueue(object["episode_ids"] as? [String] ?? [])
                return json(episodeQueueState(), etag: episodeQueue?.revision)
            }
        }
        if Self.match(route, ["me", "music-queue"]) != nil {
            if method == .get { return json(musicQueue ?? ["track_ids": [], "revision": NSNull()], etag: musicQueue?["revision"] as? String) }
            if method == .put {
                if let failure = queuePrecondition(headers, revision: musicQueue?["revision"] as? String) { return failure }
                var queue = object
                queue["revision"] = nextRevision()
                queue["updated_at"] = timestamp()
                musicQueue = queue
                return json(queue, etag: queue["revision"] as? String)
            }
        }
        if method == .get, Self.match(route, ["me", "bookmarks"]) != nil {
            let marks = bookmarkOrder.compactMap { bookmarks[$0] }
            return json([
                "bookmarks": marks.filter { $0.kind == "book_bookmark" }.map(\.json),
                "episode_bookmarks": marks.filter { $0.kind == "episode_bookmark" }.map(\.json),
            ])
        }
        if method == .post, Self.match(route, ["me", "bookmarks"]) != nil {
            let id = nextID()
            var mark = object
            mark["id"] = id
            mark["label"] = object["label"] as? String ?? ""
            let kind = object["book_id"] != nil ? "book_bookmark" : "episode_bookmark"
            if kind == "book_bookmark" { mark["completed"] = false }
            bookmarks[id] = (kind, mark)
            bookmarkOrder.append(id)
            if spokenInFeed { log(["op": "upsert", "kind": kind, "id": id, "reason": "changed", "item": ["kind": kind, kind: mark]]) }
            return json(mark, status: 201)
        }
        if method == .delete, let captures = Self.match(route, ["me", "bookmarks", "*"]) {
            guard let mark = bookmarks.removeValue(forKey: captures[0]) else { return problemReply(404, "not_found") }
            bookmarkOrder.removeAll { $0 == captures[0] }
            if spokenInFeed { log(["op": "delete", "kind": mark.kind, "id": captures[0], "reason": "deleted"]) }
            return Reply(status: 204)
        }
        if method == .get, Self.match(route, ["me", "playlists"]) != nil {
            return json(["playlists": playlistOrder.compactMap { playlists[$0] }.map(playlistSummary), "next_cursor": ""])
        }
        if method == .post, Self.match(route, ["me", "playlists"]) != nil {
            let name = object["name"] as? String ?? ""
            guard !name.isEmpty else { return problemReply(400, "invalid_request") }
            let id = createPlaylist(name: name, trackIDs: object["track_ids"] as? [String] ?? [])
            return playlistReply(id, status: 201)
        }
        if method == .get, let captures = Self.match(route, ["me", "playlists", "*"]) {
            let id = captures[0]
            guard playlists[id] != nil else { return problemReply(404, "not_found") }
            return playlistReply(id)
        }
        if let captures = (method == .put ? Self.match(route, ["me", "playlists", "*"]) : nil) ?? (method == .delete ? Self.match(route, ["me", "playlists", "*"]) : nil) ?? (method == .post ? Self.match(route, ["me", "playlists", "*", "items"]) : nil) ?? (method == .post ? Self.match(route, ["me", "playlists", "*", "items", "remove"]) : nil) ?? (method == .post ? Self.match(route, ["me", "playlists", "*", "items", "move"]) : nil) ?? (method == .put ? Self.match(route, ["me", "playlists", "*", "items", "order"]) : nil) {
            let id = captures[0]
            return editPlaylist(method, route, id: id, object, headers)
        }
        if method == .post, Self.match(route, ["me", "downloads"]) != nil {
            return createDownloads(object)
        }
        if method == .get, Self.match(route, ["me", "downloads"]) != nil {
            return listDownloads(query: query)
        }
        if method == .get, let captures = Self.match(route, ["me", "downloads", "*"]) {
            let id = captures[0]
            return getDownload(id, query: query, headers: headers)
        }
        if method == .delete, let captures = Self.match(route, ["me", "downloads", "*"]) {
            let id = captures[0]
            guard downloads.removeValue(forKey: id) != nil else { return problemReply(404, "not_found") }
            return Reply(status: 204)
        }
        if method == .post, let captures = Self.match(route, ["me", "downloads", "*", "confirm"]) {
            let id = captures[0]
            return confirmDownload(id, object)
        }
        if method == .get, let captures = Self.match(route, ["me", "downloads", "*", "files", "*"]) {
            let id = captures[0]
            let fileID = captures[1]
            return downloadFile(id, fileID, headers: headers)
        }
        return problemReply(404, "not_found")
    }

    /// Captures for each `*` when `route` has the pattern's shape.
    static func match(_ route: [String], _ pattern: [String]) -> [String]? {
        guard route.count == pattern.count else { return nil }
        var captures: [String] = []
        for (segment, expected) in zip(route, pattern) {
            if expected == "*" { captures.append(segment) } else if segment != expected { return nil }
        }
        return captures
    }

    private func byID(_ a: JSON, _ b: JSON) -> Bool {
        (a["id"] as? String ?? "") < (b["id"] as? String ?? "")
    }

    // MARK: Routes

    private func me() -> Reply {
        var grants: [JSON] = []
        for id in granted.sorted() {
            if let library = libraries[id] { grants.append(["library_id": id, "media_kinds": [library.kind]]) }
        }
        let kinds = Set(granted.compactMap { libraries[$0]?.kind })
        return json([
            "account": ["display_name": "Fake Listener", "id": "listener", "role": "listener"],
            "certificate": ["not_after": Int(now.timeIntervalSince1970) + 7 * 86_400, "renew_after": Int(now.timeIntervalSince1970) + 3 * 86_400, "renewal_available": true],
            "device": ["created": Int(now.timeIntervalSince1970), "id": deviceID, "last_seen": Int(now.timeIntervalSince1970), "source": "manual", "uri": "urn:neptone:device:fake"],
            "features": ["audiobook", "podcast", "music"].filter(kinds.contains) + ["enrollment"],
            "grants": grants,
            "limits": ["max_request_body_bytes": 16_384, "requests_per_minute": 600, "streams_per_device": 4],
            "transcoding": [
                "lossy_codec": "opus-mp4", "lossless_codec": "flac-mp4", "live_streaming": true,
                "profiles": ["music": ["original", "flac", "320", "160", "96", "24"], "podcast": ["original", "64", "32", "24"], "audiobook": ["original", "64", "32", "24"]],
            ],
            "role": "listener",
        ])
    }

    /// `c<seq>` resumes after a change; `s<offset>.<seq>` continues a snapshot.
    private func sync(_ query: [String: String]) -> Reply {
        let limit = min(Int(query["limit"] ?? "") ?? 200, 500)
        let cursor = query["cursor"] ?? ""
        if cursor.isEmpty || cursor.hasPrefix("s") {
            var offset = 0
            var at = seq
            if cursor.hasPrefix("s") {
                let parts = cursor.dropFirst().split(separator: ".")
                guard parts.count == 2, let o = Int(parts[0]), let s = Int(parts[1]), s >= cursorFloor else { return problemReply(410, "cursor_expired") }
                offset = o
                at = s
            }
            let all = snapshot()
            let page = Array(all.dropFirst(offset).prefix(limit))
            let more = offset + page.count < all.count
            return json(["changes": page, "next_cursor": more ? "s\(offset + page.count).\(at)" : "c\(at)", "has_more": more, "full_snapshot": true])
        }
        guard cursor.hasPrefix("c"), let after = Int(cursor.dropFirst()), after >= cursorFloor, after <= seq else {
            return problemReply(410, "cursor_expired")
        }
        let pending = changes.filter { $0.seq > after }
        let page = Array(pending.prefix(limit))
        let last = page.last?.seq ?? after
        return json(["changes": page.map(\.json), "next_cursor": "c\(last)", "has_more": page.count < pending.count, "full_snapshot": false])
    }

    private func snapshot() -> [JSON] {
        var result: [JSON] = []
        for id in granted.sorted() {
            if let library = libraries[id] {
                result.append(["op": "upsert", "kind": "library", "id": id, "reason": "access_granted", "library": libraryJSON(library)])
            }
        }
        func add(_ kind: String, _ items: [String: Item]) {
            let key = kind == "music_track" ? "track" : kind
            for (id, item) in items.sorted(by: { $0.key < $1.key }) where visible(item) {
                result.append(["op": "upsert", "kind": kind, "id": id, "reason": "access_granted", "item": ["kind": kind, key: item.json]])
            }
        }
        add("artist", artists)
        add("album", albums)
        add("music_track", tracks)
        if spokenInFeed {
            add("book", books)
            for (id, item) in shows.sorted(by: { $0.key < $1.key }) where visible(item) {
                result.append(["op": "upsert", "kind": "show", "id": id, "reason": "access_granted", "item": ["kind": "show", "show": showJSON(item.json)]])
            }
            for (id, item) in episodes.sorted(by: { $0.key < $1.key }) where visible(item) {
                result.append(["op": "upsert", "kind": "episode", "id": id, "reason": "access_granted", "item": ["kind": "episode", "episode": episodeJSON(item.json)]])
            }
            for id in bookProgress.keys.sorted() {
                guard let book = books[id], visible(book), let state = bookProgressState(id) else { continue }
                result.append(["op": "upsert", "kind": "book_progress", "id": id, "reason": "changed", "item": ["kind": "book_progress", "book_progress": state]])
            }
            for id in episodeProgress.keys.sorted() {
                guard let episode = episodes[id], visible(episode), let state = episodeProgressState(id) else { continue }
                result.append(["op": "upsert", "kind": "episode_progress", "id": id, "reason": "changed", "item": ["kind": "episode_progress", "episode_progress": state]])
            }
            if episodeQueue != nil {
                result.append(["op": "upsert", "kind": "episode_queue", "id": "queue", "reason": "changed", "item": ["kind": "episode_queue", "episode_queue": episodeQueueState()]])
            }
            for id in bookmarkOrder {
                guard let mark = bookmarks[id] else { continue }
                result.append(["op": "upsert", "kind": mark.kind, "id": id, "reason": "changed", "item": ["kind": mark.kind, mark.kind: mark.json]])
            }
            for id in playlistOrder {
                guard let playlist = playlists[id] else { continue }
                result.append(["op": "upsert", "kind": "playlist", "id": id, "reason": "changed", "item": ["kind": "playlist", "playlist": playlistSummary(playlist)]])
            }
            for favourite in favourites {
                result.append(["op": "upsert", "kind": "favourite", "id": "\(favourite.kind):\(favourite.id)", "reason": "changed", "favourite": favouriteJSON(favourite)])
            }
        }
        return result
    }

    private func showJSON(_ base: JSON) -> JSON {
        var json = base
        json["followed"] = follows.contains(json["id"] as? String ?? "")
        return json
    }

    private func episodeJSON(_ base: JSON) -> JSON {
        var json = base
        let state = episodeState[json["id"] as? String ?? ""]
        json["read"] = state?.read ?? false
        json["completed"] = state?.completed ?? false
        return json
    }

    private func continueListening() -> Reply {
        var bookItems: [JSON] = []
        for (id, progress) in bookProgress.sorted(by: { $0.key < $1.key }) where progress["completed"] as? Bool != true {
            guard let book = books[id], visible(book) else { continue }
            bookItems.append(["book_id": id, "title": book.json["title"] ?? "", "available": true, "chapter": "", "position": progress.filter { $0.key != "updated_at" }])
        }
        var episodeItems: [JSON] = []
        for (id, progress) in episodeProgress.sorted(by: { $0.key < $1.key }) where progress["completed"] as? Bool != true {
            guard let episode = episodes[id], visible(episode) else { continue }
            episodeItems.append(["episode_id": id, "show_id": Self.showID, "title": episode.json["title"] ?? "", "available": true, "position": progress.filter { $0.key != "updated_at" }])
        }
        return json(["books": bookItems, "episodes": episodeItems])
    }

    private func home() -> Reply {
        let recent = tracks.values.filter(visible).sorted { ($0.json["track_number"] as? Int ?? 0) < ($1.json["track_number"] as? Int ?? 0) }
        return json([
            "recently_added": recent.map { ["kind": "music_track", "track": $0.json] },
            "recently_played": [],
            "continue_listening": bookProgress.compactMap { id, progress -> JSON? in
                guard let book = books[id], visible(book), progress["completed"] as? Bool != true else { return nil }
                return ["item": ["kind": "book", "book": book.json.filter { $0.key != "tracks" }], "track_id": progress["track_id"] ?? NSNull(), "position_ms": progress["position_ms"] ?? 0, "updated_at": progress["updated_at"] ?? timestamp()]
            },
        ])
    }

    private func search(_ q: String, kinds: String?) -> Reply {
        let needle = q.lowercased()
        var results: [JSON] = []
        for item in artists.values.filter(visible) where (item.json["name"] as? String ?? "").lowercased().contains(needle) {
            results.append(["kind": "artist", "artist": item.json])
        }
        for item in albums.values.filter(visible) where (item.json["title"] as? String ?? "").lowercased().contains(needle) {
            results.append(["kind": "album", "album": item.json])
        }
        for item in tracks.values.filter(visible) where (item.json["title"] as? String ?? "").lowercased().contains(needle) {
            results.append(["kind": "music_track", "track": item.json])
        }
        for item in books.values.filter(visible) where (item.json["title"] as? String ?? "").lowercased().contains(needle) {
            results.append(["kind": "book", "book": item.json.filter { $0.key != "tracks" }])
        }
        for item in shows.values.filter(visible) where (item.json["title"] as? String ?? "").lowercased().contains(needle) {
            results.append(["kind": "show", "show": item.json])
        }
        for item in episodes.values.filter(visible) where (item.json["title"] as? String ?? "").lowercased().contains(needle) {
            results.append(["kind": "episode", "episode": episodeJSON(item.json)])
        }
        if let kinds {
            let allowed = Set(kinds.split(separator: ",").map(String.init))
            results = results.filter { allowed.contains($0["kind"] as? String ?? "") }
        }
        return json(["results": results, "next_cursor": ""])
    }

    /// A tiny valid JPEG header followed by filler: enough for the loader's signature check.
    private func artwork(_ hash: String, size: String?) -> Reply {
        guard hash == Self.artworkHash else { return problemReply(404, "not_found") }
        let size = size ?? "600"
        var headers = HTTPFields()
        headers[.contentType] = "image/jpeg"
        headers[.eTag] = "\"\(hash)-\(size)\""
        return Reply(status: 200, body: Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x42, count: 64) + Data([0xFF, 0xD9]), headers: headers)
    }

    // MARK: Progress

    /// `If-None-Match: *` creates; `If-Match` must name the current revision; neither is 428.
    private func precondition(_ current: String?, _ headers: HTTPFields) -> Reply? {
        let ifMatch = headers[.ifMatch]
        let ifNoneMatch = headers[.ifNoneMatch]
        switch (current, ifMatch, ifNoneMatch) {
        case (nil, _, "*"): return nil
        case (nil, .some, _): return problemReply(412, "stale_revision")
        case (.some, _, "*"): return problemReply(412, "stale_revision")
        case (.some(let revision), .some(let match), _): return match == "\"\(revision)\"" ? nil : problemReply(412, "stale_revision")
        default: return problemReply(428, "precondition_required")
        }
    }

    private func putBookProgress(_ id: String, _ object: JSON, _ headers: HTTPFields) -> Reply {
        guard let book = books[id], visible(book) else { return problemReply(404, "not_found") }
        if let failed = precondition(bookProgress[id]?["revision"] as? String, headers) { return failed }
        guard let trackID = object["track_id"] as? String,
              let track = bookTracks(id).first(where: { $0["id"] as? String == trackID }),
              let position = object["position_ms"] as? Int, position >= 0, position <= (track["duration_ms"] as? Int ?? 0)
        else { return problemReply(400, "invalid_request") }
        guard object["media_revision"] as? String == track["media_revision"] as? String else { return problemReply(409, "media_revision_changed") }
        let revision = nextRevision()
        let saved: JSON = ["track_id": trackID, "position_ms": position, "media_revision": track["media_revision"] ?? "", "completed": object["completed"] as? Bool ?? false, "revision": revision]
        bookProgress[id] = saved.merging(["updated_at": timestamp()]) { a, _ in a }
        if let state = bookProgressState(id) { spokenChange(kind: "book_progress", id: id, item: state) }
        return json(saved, etag: revision)
    }

    private func putEpisodeProgress(_ id: String, _ object: JSON, _ headers: HTTPFields) -> Reply {
        guard let episode = episodes[id], visible(episode) else { return problemReply(404, "not_found") }
        if let failed = precondition(episodeProgress[id]?["revision"] as? String, headers) { return failed }
        guard let edition = object["edition_id"] as? String, let position = object["position_ms"] as? Int, position >= 0 else { return problemReply(400, "invalid_request") }
        guard edition == episode.json["edition_id"] as? String else { return problemReply(409, "edition_changed") }
        let revision = nextRevision()
        let saved: JSON = ["edition_id": edition, "position_ms": position, "completed": object["completed"] as? Bool ?? false, "revision": revision]
        episodeProgress[id] = saved.merging(["updated_at": timestamp()]) { a, _ in a }
        if let state = episodeProgressState(id) { spokenChange(kind: "episode_progress", id: id, item: state) }
        return json(saved, etag: revision)
    }

    // MARK: Favourites and playlists

    private func listFavourites() -> Reply {
        json(["favourites": favourites.map { favourite -> JSON in
            ["kind": favourite.kind, "id": favourite.id, "favourited_at": timestamp(favourite.at)]
        }, "next_cursor": ""])
    }

    private func playlistSummary(_ playlist: JSON) -> JSON {
        let entries = playlist["entries"] as? [JSON] ?? []
        var summary = playlist.filter { $0.key != "entries" }
        summary["item_count"] = entries.count
        summary["duration_ms"] = entries.count * 30_000
        summary["artwork_hashes"] = []
        return summary
    }

    private func playlistReply(_ id: String, status: Int = 200) -> Reply {
        guard let playlist = playlists[id] else { return problemReply(404, "not_found") }
        var full = playlistSummary(playlist)
        full["entries"] = playlist["entries"] ?? []
        return json(full, status: status, etag: playlist["revision"] as? String)
    }

    private func editPlaylist(_ method: HTTPRequest.Method, _ route: [String], id: String, _ object: JSON, _ headers: HTTPFields) -> Reply {
        guard var playlist = playlists[id] else { return problemReply(404, "not_found") }
        guard let ifMatch = headers[.ifMatch] else { return problemReply(428, "precondition_required") }
        guard ifMatch == "\"\(playlist["revision"] as? String ?? "")\"" else { return problemReply(412, "stale_revision") }
        var entries = playlist["entries"] as? [JSON] ?? []
        switch (method, route.count) {
        case (.delete, _):
            playlists[id] = nil
            playlistOrder.removeAll { $0 == id }
            return Reply(status: 204)
        case (.put, 3):
            guard let name = object["name"] as? String, !name.isEmpty else { return problemReply(400, "invalid_request") }
            playlist["name"] = name
            playlist["description"] = object["description"] as? String ?? ""
            if let ids = object["track_ids"] as? [String] { entries = ids.map(entry) }
        case (.post, 4):
            let ids = object["track_ids"] as? [String] ?? []
            let added = ids.map(entry)
            if let position = object["position"] as? Int, position <= entries.count {
                entries.insert(contentsOf: added, at: position)
            } else {
                entries += added
            }
        case (.post, 5) where route.last == "move":
            let moving = object["entry_id"] as? String ?? ""
            let anchor = (object["before"] ?? object["after"]) as? String ?? ""
            guard (object["before"] == nil) != (object["after"] == nil), moving != anchor,
                  let from = entries.firstIndex(where: { $0["entry_id"] as? String == moving }),
                  entries.contains(where: { $0["entry_id"] as? String == anchor })
            else { return problemReply(409, "playlist_entry_missing") }
            let moved = entries.remove(at: from)
            let to = entries.firstIndex { $0["entry_id"] as? String == anchor }!
            entries.insert(moved, at: object["before"] != nil ? to : to + 1)
        case (.post, 5):
            let remove = Set(object["entry_ids"] as? [String] ?? [])
            entries.removeAll { remove.contains($0["entry_id"] as? String ?? "") }
        case (.put, 5):
            let order = object["entry_ids"] as? [String] ?? []
            let byID = Dictionary(entries.map { ($0["entry_id"] as? String ?? "", $0) }, uniquingKeysWith: { a, _ in a })
            guard Set(order) == Set(byID.keys), order.count == entries.count else { return problemReply(422, "invalid_order") }
            entries = order.compactMap { byID[$0] }
        default:
            return problemReply(404, "not_found")
        }
        playlist["entries"] = entries
        playlist["revision"] = nextRevision()
        playlist["updated_at"] = timestamp()
        playlists[id] = playlist
        return playlistReply(id)
    }

    // MARK: Representations

    private func representation(_ profile: String, _ id: String, url: String, spoken: Bool) -> Schemas.Representation {
        let bytes = audio[id]
        let original = profile == "original"
        return Schemas.Representation(
            profile: Schemas.Profile(rawValue: profile) ?? .original,
            codec: original ? "mp3" : (spoken ? "opus" : "aac"),
            container: original ? "mp3" : (spoken ? "ogg" : "m4a"),
            mimeType: original ? "audio/mpeg" : (spoken ? "audio/ogg" : "audio/mp4"),
            bitrateKbps: Int(profile) ?? 128, sampleRateHz: original ? 44_100 : 48_000, channels: 2, lossless: false,
            estimatedBytes: Int64(bytes?.count ?? 0),
            bytes: original ? Int64(bytes?.count ?? 0) : nil,
            sha256: original ? bytes.map(Self.sha256) : nil,
            ready: original,
            url: url + (original ? "" : "?profile=\(profile)")
        )
    }

    private func trackRepresentations(_ id: String) -> Reply {
        guard let item = tracks[id], visible(item) else { return problemReply(404, "not_found") }
        let url = "/v1/music/tracks/\(id)/audio"
        return encoded(Schemas.TrackRepresentations(
            trackId: id, audioVersion: item.json["audio_version"] as? String ?? "",
            representations: ["original", "320", "160", "96"].map { representation($0, id, url: url, spoken: false) }
        ))
    }

    private func episodeRepresentations(_ id: String) -> Reply {
        guard let item = episodes[id], visible(item) else { return problemReply(404, "not_found") }
        let url = "/v1/episodes/\(id)/audio"
        return encoded(Schemas.EpisodeRepresentations(
            episodeId: id, editionId: .init(value1: item.json["edition_id"] as? String ?? ""),
            mediaRevision: .init(value1: Self.sha256(Data((item.json["edition_id"] as? String ?? id).utf8))),
            representations: ["original", "64", "32"].map { representation($0, id, url: url, spoken: true) }
        ))
    }

    private func bookRepresentations(_ id: String) -> Reply {
        guard let item = books[id], visible(item) else { return problemReply(404, "not_found") }
        let tracks = bookTracks(id).map { track -> Schemas.BookTrackRepresentations in
            let trackID = track["id"] as? String ?? ""
            return Schemas.BookTrackRepresentations(
                trackId: trackID, mediaRevision: track["media_revision"] as? String ?? "",
                representations: ["original", "64", "32"].map { representation($0, trackID, url: "/v1/tracks/\(trackID)/audio", spoken: true) }
            )
        }
        return encoded(Schemas.BookRepresentations(bookId: id, tracks: tracks, totals: []))
    }

    // MARK: Downloads

    private func createDownloads(_ object: JSON) -> Reply {
        let items = object["items"] as? [JSON] ?? []
        guard !items.isEmpty else { return problemReply(400, "invalid_request") }
        var created: [Schemas.Download] = []
        for item in items {
            guard let kind = item["kind"] as? String, let id = item["id"] as? String, let profile = item["profile"] as? String else {
                return problemReply(400, "invalid_request")
            }
            var files: [(String, String, String, String)] = []
            switch kind {
            case "music_track":
                guard let track = tracks[id], visible(track) else { return problemReply(404, "not_found") }
                files = [(nextID(), id, "music_track", track.json["audio_version"] as? String ?? "")]
            case "episode":
                guard let episode = episodes[id], visible(episode) else { return problemReply(404, "not_found") }
                files = [(nextID(), id, "episode", episode.json["edition_id"] as? String ?? "")]
            case "book":
                guard let book = books[id], visible(book) else { return problemReply(404, "not_found") }
                files = bookTracks(id).map { (nextID(), $0["id"] as? String ?? "", "book_track", $0["media_revision"] as? String ?? "") }
            case "album":
                let members = tracks.filter { visible($0.value) && (($0.value.json["album"] as? JSON)?["id"] as? String) == id }
                    .sorted { ($0.value.json["track_number"] as? Int ?? 0) < ($1.value.json["track_number"] as? Int ?? 0) }
                guard !members.isEmpty else { return problemReply(404, "not_found") }
                files = members.map { (nextID(), $0.key, "music_track", $0.value.json["audio_version"] as? String ?? "") }
            case "playlist":
                // A snapshot of the playlist as it is now.
                guard let playlist = playlists[id] else { return problemReply(404, "not_found") }
                let trackIDs = (playlist["entries"] as? [JSON] ?? []).compactMap { $0["track_id"] as? String }
                files = trackIDs.compactMap { trackID in tracks[trackID].map { (nextID(), trackID, "music_track", $0.json["audio_version"] as? String ?? "") } }
            default:
                return problemReply(422, "unsupported_kind")
            }
            // One request per device, item and profile: asking again returns the same one.
            if let existing = downloads.values.first(where: { $0.kind == kind && $0.itemID == id && $0.profile == profile && !$0.stale }) {
                created.append(download(existing))
                continue
            }
            let job = DownloadJob(id: nextID(), kind: kind, itemID: id, profile: profile, revision: nextRevision(), files: files.map { ($0.0, $0.1, $0.2, $0.3) }, created: now)
            downloads[job.id] = job
            created.append(download(job))
        }
        return encoded(Schemas.DownloadsCreated(downloads: created), status: 201)
    }

    /// `GET /me/downloads`: this device's downloads, newest first, paged by an offset cursor.
    private func listDownloads(query: [String: String]) -> Reply {
        let all = downloads.values.sorted { ($0.created, $0.id) > ($1.created, $1.id) }
        let start = query["cursor"].flatMap(Int.init) ?? 0
        let limit = min(max(query["limit"].flatMap(Int.init) ?? 50, 1), 100)
        let page = all.dropFirst(start).prefix(limit)
        let next = start + page.count < all.count ? String(start + page.count) : ""
        let summaries: [[String: Any]] = page.map { job in
            let download = download(job)
            return [
                "id": job.id, "device_id": deviceID, "kind": job.kind, "item_id": job.itemID, "profile": job.profile,
                "state": download.state.rawValue, "revision": job.revision, "files_total": download.filesTotal,
                "files_ready": download.filesReady, "estimated_bytes": download.estimatedBytes, "bytes": download.bytes as Any? ?? NSNull(),
                "failure_code": NSNull(), "created_at": timestamp(job.created), "updated_at": timestamp()
            ]
        }
        listDownloadCalls += 1
        return json(["downloads": summaries, "next_cursor": next])
    }

    private func fileState(_ job: DownloadJob) -> Schemas.DownloadState {
        if job.stale { return .stale }
        if job.profile == "original" { return .ready }
        if job.polls >= transcodePolls { return .ready }
        return job.polls == 0 ? .queued : .transcoding
    }

    private func download(_ job: DownloadJob) -> Schemas.Download {
        let state = fileState(job)
        let files = job.files.enumerated().map { index, file -> Schemas.DownloadFile in
            let bytes = audio[file.itemID] ?? Data()
            let failed = failedFiles.contains(file.itemID)
            let ready = state == .ready && !failed
            return Schemas.DownloadFile(
                fileId: file.fileID,
                kind: Schemas.DownloadFile.KindPayload(rawValue: file.kind) ?? .musicTrack,
                itemId: file.itemID, mediaVersion: file.mediaVersion, ordinal: index,
                profile: Schemas.Profile(rawValue: job.profile) ?? .original,
                codec: "mp3", container: "mp3", mimeType: "audio/mpeg", bitrateKbps: 128, state: failed ? .failed : state,
                estimatedBytes: Int64(bytes.count), bytes: ready ? Int64(bytes.count) : nil,
                sha256: ready ? Self.sha256(bytes) : nil,
                url: "/v1/me/downloads/\(job.id)/files/\(file.fileID)",
                confirmedAt: job.confirmedFiles.contains(file.fileID) ? job.confirmed : nil,
                failureCode: failed ? .encodeFailed : nil
            )
        }
        return Schemas.Download(
            id: job.id, deviceId: deviceID, kind: Schemas.DownloadKind(rawValue: job.kind) ?? .musicTrack, itemId: job.itemID,
            profile: Schemas.Profile(rawValue: job.profile) ?? .original, state: state, revision: job.revision,
            filesTotal: files.count, filesReady: state == .ready ? files.count : 0,
            estimatedBytes: files.reduce(0) { $0 + $1.estimatedBytes }, bytes: state == .ready ? files.reduce(0) { $0 + ($1.bytes ?? 0) } : nil,
            createdAt: job.created, updatedAt: now,
            files: files
        )
    }

    private func getDownload(_ id: String, query: [String: String], headers: HTTPFields) -> Reply {
        guard var job = downloads[id] else { return problemReply(404, "not_found") }
        // Waiting lets the "transcode" advance one step.
        if query["wait"] != nil, !job.stale, fileState(job) != .ready {
            job.polls += 1
            job.revision = nextRevision()
            downloads[id] = job
        }
        if headers[.ifNoneMatch] == "\"\(job.revision)\"" {
            var fields = HTTPFields()
            fields[.eTag] = "\"\(job.revision)\""
            return Reply(status: 304, headers: fields)
        }
        return encoded(download(job), etag: job.revision)
    }

    private func confirmDownload(_ id: String, _ object: JSON) -> Reply {
        guard var job = downloads[id] else { return problemReply(404, "not_found") }
        guard !job.stale else { return problemReply(409, "download_stale") }
        let confirmations = object["files"] as? [JSON] ?? []
        for confirmation in confirmations {
            guard let fileID = confirmation["file_id"] as? String, let file = job.files.first(where: { $0.fileID == fileID }),
                  confirmation["sha256"] as? String == Self.sha256(audio[file.itemID] ?? Data())
            else { return problemReply(409, "sha256_mismatch") }
        }
        job.confirmed = now
        for confirmation in confirmations {
            if let fileID = confirmation["file_id"] as? String { job.confirmedFiles.insert(fileID) }
        }
        job.revision = nextRevision()
        downloads[id] = job
        return encoded(download(job), etag: job.revision)
    }

    private func downloadFile(_ id: String, _ fileID: String, headers: HTTPFields) -> Reply {
        guard let job = downloads[id], let file = job.files.first(where: { $0.fileID == fileID }) else { return problemReply(404, "not_found") }
        guard !job.stale else { return problemReply(410, "download_stale") }
        guard fileState(job) == .ready, let bytes = audio[file.itemID] else { return problemReply(409, "representation_not_ready", retryAfter: 1) }
        let etag = "\"\(Self.sha256(bytes))\""
        var fields = HTTPFields()
        fields[.contentType] = "audio/mpeg"
        fields[.eTag] = etag
        fields[.acceptRanges] = "bytes"
        if let range = headers[.range], headers[.ifRange].map({ $0 == etag }) ?? true, let parsed = Self.parseRange(range, length: bytes.count) {
            fields[.contentRange] = "bytes \(parsed.lowerBound)-\(parsed.upperBound - 1)/\(bytes.count)"
            return Reply(status: 206, body: bytes.subdata(in: parsed), headers: fields)
        }
        return Reply(status: 200, body: bytes, headers: fields)
    }

    // MARK: Helpers

    static func parseRange(_ header: String, length: Int) -> Range<Int>? {
        guard header.hasPrefix("bytes=") else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int(parts[0]), start < length else { return nil }
        let end = parts[1].isEmpty ? length - 1 : min(Int(parts[1]) ?? length - 1, length - 1)
        guard end >= start else { return nil }
        return start ..< end + 1
    }

    static func audioBytes(seed: String, count: Int) -> Data {
        var generator = SplitMix(seed: seed.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 })
        // An MP3 frame header first, so the bytes sniff as audio.
        var data = Data([0xFF, 0xFB, 0x90, 0x64])
        data.reserveCapacity(count)
        while data.count < count { data.append(UInt8(truncatingIfNeeded: generator.next())) }
        return data
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
#endif
