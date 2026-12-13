import Foundation

/// The demo library, expressed as server-style domain models. It backs the `Mock*Repository`
/// types used by previews, unit tests and the `-useMockData` launch argument.
///
/// Ids are prefixed the way NeptoneD's opaque ids will look (`tr_`, `al_`, `ep_`, `bk_` …).
/// Artwork is referenced by a content hash; `MockCatalog.artworkAssets` maps those hashes back
/// to the bundled demo images.
enum MockCatalog {
    // MARK: Artwork

    static func artwork(_ assetName: String) -> ArtworkRef {
        ArtworkRef(contentHash: ContentDigest.sha256("neptone-demo-artwork:\(assetName)"))
    }

    /// Content hash → bundled asset name.
    static let artworkAssets: [String: String] = {
        let names = (1...6).map { "Cover\($0)" } + (1...16).map { "Record\($0)" }
            + (1...16).map { "Spoken\($0)" } + ["NightOrchard", "NightOrchardSquare", "NeptunePortrait", "NeptuneCabin"]
        return Dictionary(uniqueKeysWithValues: names.map { (artwork($0).contentHash, $0) })
    }()

    static func audioVersion(_ id: String) -> AudioVersion {
        ContentDigest.sha256("neptone-demo-audio:\(id)")
    }

    // MARK: Music

    static let tracks: [Track] = {
        let all = albumSpecs.flatMap(\.tracks)
        // Keep the original demo ordering: the four featured songs first.
        let featured = ["tr_river-road", "tr_ember-song", "tr_blue-hour", "tr_small-hours"]
        return featured.compactMap { id in all.first { $0.id == id } } + all.filter { !featured.contains($0.id) }
    }()

    static let albums: [Album] = albumSpecs.map(\.album)

    static let artists: [Artist] = {
        var seen = Set<String>()
        return albumSpecs.compactMap { spec in
            guard seen.insert(spec.album.artistID).inserted else { return nil }
            return Artist(id: spec.album.artistID, name: spec.album.artistName, artwork: spec.album.artwork)
        }
    }()

    static let lanternRadioPlaylistID = "pl_lantern-radio"

    static let playlists: [Playlist] = [
        playlist("lantern-radio", "Lantern Radio", [
            "River Road", "Ember Song", "The Small Hours", "Counter Seat Seven",
            "The Heron Stays", "Sandstone Before Rain", "The Orchard Turn"
        ]),
        playlist("slow-morning", "Slow Morning", [
            "Orange Peel Sonata", "Kitchen Fog", "Dust on Middle C", "Rookery",
            "Saturday on the Veranda", "Sun in a Paper Bag", "Stillwater at Five"
        ]),
        playlist("last-train", "Last Train Out", [
            "First Car North", "Third Fare Downtown", "Last Service to River Quay", "The Switchyard Sleeps",
            "Fifth Floor, No Elevator", "Please Drop Me Here", "Terminus at First Light"
        ]),
        playlist("blue-hour", "The Blue Hour", [
            "Blue Hour", "A Kindly Blue Note", "Ripple One", "Luna in the Hallway",
            "A Small Sail Out of Sight", "The Mountain Doubles", "One Window Still Awake"
        ]),
        playlist("windows-down", "Windows Down", [
            "Red Petal Riot", "Lizard Crossing", "Three Blocks of Sun", "The Parrot Knows Our Names",
            "Hoist the Lateen", "Soft Shoulder", "Feathers on a Telephone Wire"
        ]),
        playlist("lights-low", "Lights Low", [
            "Porchlight Waltz", "A Curtain in August", "Balcony for One", "Cold Neon",
            "A Pedal for the Rain", "Circles Under Glass", "Flight Into Morning"
        ])
    ]

    // MARK: Podcasts

    static let shows: [Show] = showSpecs.map(\.show)

    static let episodes: [Episode] = {
        let all = showSpecs.flatMap(\.episodes)
        let featured = ["ep_moss-and-moonlight", "ep_star-map", "ep_weather-station"]
        return featured.compactMap { id in all.first { $0.id == id } } + all.filter { !featured.contains($0.id) }
    }()

    static let recentShowIDs: [Show.ID] = [
        "Signals After Sundown", "Field Guide to the Dark", "Market at First Light",
        "Room Tone", "The Unquiet Orbit", "Small Green Hours"
    ].map { "sh_" + slug($0) }

    // MARK: Audiobooks

    static let nightOrchardID = "bk_night-orchard"
    static let glassGardenID = "bk_glass-garden"

    static let books: [Book] = [
        book("night-orchard", "The Night Orchard", by: "Mara Vale", readBy: "Rowan Hart",
             artwork: "NightOrchardSquare", wide: "NightOrchard", order: 12, isNew: true, chapterStarts: [
                ("The Letter", 0), ("The Ridge Road", 3_120), ("An Evening at Lowmere", 5_730),
                ("Light in the Orchard", 8_280), ("The First Frost", 11_220), ("What the Trees Remember", 14_380)
             ], duration: 17_340),
        book("glass-garden", "The Keeper of the Glass Garden", by: "Jules Arden", readBy: "Noor Ellis",
             artwork: "Cover6", series: "The Glass Garden Chronicles", volume: 1, order: 2, isNew: false, chapterStarts: [
                ("A Key of Green Glass", 0), ("The Rain House", 2_850), ("An Unlikely Winter", 6_430), ("Under the Bell Jar", 9_720)
             ], duration: 12_680),
        book("quiet-point", "The Lighthouse at Quiet Point", by: "Mara Vale", readBy: "Rowan Hart",
             artwork: "Spoken5", series: "The North Coast Books", volume: 1, order: 3, chapters: [
                ("The Lamp Log", 2_590), ("A Boat Against the Tide", 3_360), ("Fog on the Stairs", 2_450),
                ("An Hour Before Morning", 3_070), ("The New Keeper", 2_790)
             ]),
        book("fox-at-low-water", "The Fox at Low Water", by: "Mara Vale", readBy: "Rowan Hart",
             artwork: "Spoken6", series: "The North Coast Books", volume: 2, order: 11, chapters: [
                ("Tracks Across the Causeway", 2_310), ("The Sandglass", 2_070), ("Men Who Wait for Water", 3_038),
                ("A Quick White Shape", 2_733), ("The Far Side of the Tide", 3_570)
             ]),
        book("borrowed-lights", "A Sky of Borrowed Lights", by: "Celia Voss", readBy: "Asha Quinn",
             artwork: "Spoken7", series: "Latitude Letters", volume: 2, order: 14, chapters: [
                ("The Blue Bus North", 2_574), ("Station Thirteen", 2_660), ("A Sky Full of Weather", 3_408),
                ("The Debt of Light", 3_820), ("Letters from the Dark", 2_875)
             ]),
        book("gate-through-roses", "A Gate Through the Roses", by: "Jules Arden", readBy: "Noor Ellis",
             artwork: "Spoken8", series: "The Glass Garden Chronicles", volume: 2, order: 13, chapters: [
                ("Pruning Season", 2_720), ("The Cracked Hinge", 3_164), ("A Room on the Far Side", 2_898),
                ("The Root That Would Not Die", 3_425), ("The Unguarded Gate", 3_294)
             ]),
        book("brindle-lane", "The Locksmith of Brindle Lane", by: "Keon Bell", readBy: "Imani Rivers",
             artwork: "Spoken9", series: "The Brass Atlas", volume: 1, order: 1, chapters: [
                ("A Key in the Post", 2_106), ("Behind the Window Display", 2_590), ("No Lock on the Bridge", 3_064),
                ("A City Behind the Door", 3_500), ("The Fifth Tumbler", 2_873)
             ]),
        book("lavender-keep", "Lavender Keep", by: "Jules Arden", readBy: "Elsie Shaw",
             artwork: "Spoken10", order: 9, chapters: [
                ("Hedgerow in Bloom", 2_118), ("A Supper for Nobody", 2_541), ("The East Tower", 2_997),
                ("Oil of Lavender", 3_094), ("The Doors Stay Open", 2_870)
             ]),
        book("lost-sundays", "The Railway of Lost Sundays", by: "Celia Voss", readBy: "Daniel Tan",
             artwork: "Spoken11", order: 8, chapters: [
                ("A Ticket Dated Tomorrow", 2_356), ("Timetable for a Holiday", 3_112), ("The Station Without a Name", 2_960),
                ("Sundays at Mile Zero", 3_876), ("Arrival Before Departure", 2_728)
             ]),
        book("measure-of-redwoods", "The Measure of the Redwoods", by: "Celia Voss", readBy: "Asha Quinn",
             artwork: "Spoken12", series: "Latitude Letters", volume: 1, order: 4, chapters: [
                ("The Surveyor’s Daughter", 2_511), ("The Rope Ladder", 2_430), ("A Map of the Canopy", 3_186),
                ("People Who Count Rings", 2_907), ("A Write-Up for the Forest", 3_218)
             ]),
        book("balloon-for-morning", "A Balloon for Morning", by: "Nella Rowan", readBy: "Imogen Roth",
             artwork: "Spoken13", order: 10, chapters: [
                ("The Envelope", 1_940), ("Gasworks at Dawn", 2_274), ("Over the Beck", 2_176),
                ("The Village Below", 2_590), ("An Early Landing", 2_980)
             ]),
        book("whale-inside-map", "The Whale Inside the Map", by: "Keon Bell", readBy: "Imani Rivers",
             artwork: "Spoken14", series: "The Brass Atlas", volume: 2, order: 6, chapters: [
                ("Soundings Off the Cape", 2_172), ("The Fold in the Chart", 2_790), ("Inside the Whale Road", 2_849),
                ("An Island That Sings", 3_620), ("Pencil Marks at Sea", 2_950)
             ]),
        book("marlow-crossing", "The Bakery at Marlow Crossing", by: "Nella Rowan", readBy: "Imogen Roth",
             artwork: "Spoken15", order: 5, chapters: [
                ("A Sack of Rye", 2_190), ("The Counter at Six", 2_588), ("Loaves for the Crossing", 2_749),
                ("Who Keeps the Starter?", 2_307), ("A Light in the Bakery", 3_009)
             ]),
        book("raven-longitude", "A Raven Called Longitude", by: "Keon Bell", readBy: "Imani Rivers",
             artwork: "Spoken16", series: "The Brass Atlas", volume: 3, order: 7, chapters: [
                ("Beak Marks on the Compass", 2_416), ("Wing Over the Canal", 2_398), ("The Brass Meridian", 2_887),
                ("A Country in the West", 3_413), ("Though the Map Is Finished", 3_107)
             ])
    ]

    static let recentBookIDs: [Book.ID] = [nightOrchardID]

    static let savedPositions: [MediaRef: TimeInterval] = [MediaRef(.audiobooks, nightOrchardID): 9_240]

    // MARK: Builders

    static func slug(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .init(identifier: "en_US"))
        var result = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII {
                result.unicodeScalars.append(scalar)
            } else if !result.hasSuffix("-") && !result.isEmpty {
                result += "-"
            }
        }
        return result.hasSuffix("-") ? String(result.dropLast()) : result
    }

    private struct SongSpec {
        let title: String
        let duration: TimeInterval
        var id: String?

        init(_ title: String, _ duration: TimeInterval, id: String? = nil) {
            self.title = title
            self.duration = duration
            self.id = id
        }
    }

    private struct AlbumSpec {
        let album: Album
        let tracks: [Track]

        init(_ title: String, by artist: String, artwork assetName: String, order: Int, songs: [SongSpec]) {
            let artistID = "ar_" + MockCatalog.slug(artist)
            let artwork = MockCatalog.artwork(assetName)
            let album = Album(
                id: "al_" + MockCatalog.slug(title),
                title: title,
                artistID: artistID,
                artistName: artist,
                artwork: artwork,
                releaseOrder: order
            )
            self.album = album
            tracks = songs.enumerated().map { offset, song in
                let number = offset + 1
                let id = "tr_" + (song.id ?? "album-\(order)-track-\(number)")
                return Track(
                    id: id,
                    title: song.title,
                    artistID: artistID,
                    artistName: artist,
                    albumID: album.id,
                    albumTitle: title,
                    trackNumber: number,
                    duration: song.duration,
                    audioVersion: MockCatalog.audioVersion(id),
                    artwork: artwork,
                    releaseOrder: order * 100 + number
                )
            }
        }
    }

    private struct ShowSpec {
        let show: Show
        let episodes: [Episode]

        init(_ title: String, artwork assetName: String, episodes specs: [(number: Int, title: String, order: Int, duration: TimeInterval, id: String?, isNew: Bool?)]) {
            let showID = "sh_" + MockCatalog.slug(title)
            let artwork = MockCatalog.artwork(assetName)
            show = Show(id: showID, title: title, author: nil, artwork: artwork)
            episodes = specs.map { spec in
                let id = "ep_" + (spec.id ?? "\(assetName.lowercased())-episode-\(spec.number)")
                return Episode(
                    id: id,
                    showID: showID,
                    showTitle: title,
                    title: spec.title,
                    number: spec.number,
                    publishedOrder: spec.order,
                    duration: spec.duration,
                    audioVersion: MockCatalog.audioVersion(id),
                    artwork: artwork,
                    isNew: spec.isNew ?? (spec.order >= 25)
                )
            }
        }
    }

    private static func playlist(_ id: String, _ title: String, _ titles: [String]) -> Playlist {
        Playlist(
            id: "pl_" + id,
            title: title,
            trackIDs: titles.compactMap { title in tracks.first { $0.title == title }?.id },
            revision: "00000000000000000000000000000001"
        )
    }

    private static func book(
        _ id: String,
        _ title: String,
        by author: String,
        readBy narrator: String,
        artwork: String,
        wide: String? = nil,
        series: String? = nil,
        volume: Int = 0,
        order: Int,
        isNew: Bool? = nil,
        chapters: [(title: String, duration: TimeInterval)] = [],
        chapterStarts: [(title: String, start: TimeInterval)] = [],
        duration fixedDuration: TimeInterval? = nil
    ) -> Book {
        var starts = chapterStarts
        var total = fixedDuration ?? 0
        if starts.isEmpty {
            var cursor: TimeInterval = 0
            starts = chapters.map { chapter in
                defer { cursor += chapter.duration }
                return (chapter.title, cursor)
            }
            total = cursor
        }
        let bookID = "bk_" + id
        let timeline = starts.enumerated().map { offset, chapter in
            Chapter(id: String(offset + 1), title: chapter.title, start: chapter.start)
        }
        let segments = timeline.enumerated().map { offset, chapter in
            let end = offset + 1 < timeline.count ? timeline[offset + 1].start : total
            return BookTrack(
                id: "\(bookID)-file-\(offset + 1)",
                index: offset,
                start: chapter.start,
                duration: end - chapter.start,
                audioVersion: audioVersion("\(bookID)-file-\(offset + 1)")
            )
        }
        return Book(
            id: bookID,
            title: title,
            authors: [author],
            narrators: [narrator],
            series: series.map { BookSeries(title: $0, position: volume) },
            artwork: MockCatalog.artwork(artwork),
            wideArtwork: wide.map(MockCatalog.artwork),
            duration: total,
            audioVersion: audioVersion(bookID),
            chapters: timeline,
            tracks: segments,
            releaseOrder: order,
            isNew: isNew ?? (order >= 7)
        )
    }

    private static let albumSpecs: [AlbumSpec] = [
        AlbumSpec("Field Notes", by: "Juniper & Ash", artwork: "Cover1", order: 1, songs: [
            SongSpec("River Road", 234, id: "river-road"), SongSpec("The Small Hours", 198, id: "small-hours"),
            SongSpec("Copper Leaves", 215), SongSpec("The Fence at Alder Creek", 249), SongSpec("Pocket Full of Rain", 207),
            SongSpec("Stones in the Hem", 251), SongSpec("A Far Green Light", 289)
        ]),
        AlbumSpec("The Long Way Home", by: "Lark & Lantern", artwork: "Cover2", order: 2, songs: [
            SongSpec("Ember Song", 269, id: "ember-song"), SongSpec("Soft Shoulder", 190), SongSpec("The Orchard Turn", 230),
            SongSpec("Mile 103", 201), SongSpec("Two Pennies on the Dashboard", 236), SongSpec("Wind at the County Line", 274),
            SongSpec("Salt in the Glovebox", 212)
        ]),
        AlbumSpec("Rooms for Weather", by: "Milo Finch", artwork: "Cover3", order: 3, songs: [
            SongSpec("Blue Hour", 312, id: "blue-hour"), SongSpec("Kitchen Fog", 176), SongSpec("A Curtain in August", 243),
            SongSpec("The Barometer Room", 219), SongSpec("Window Facing East", 288), SongSpec("Thunder Upstairs", 234),
            SongSpec("The Roof Between Storms", 321)
        ]),
        AlbumSpec("Where the Herons Land", by: "Juniper & Ash", artwork: "Record1", order: 4, songs: [
            SongSpec("The Evening Wades In", 275), SongSpec("Rookery", 199), SongSpec("Feathers on a Telephone Wire", 198),
            SongSpec("Bend in the Marsh", 231), SongSpec("Dusk in the Reeds", 277), SongSpec("The Heron Stays", 245),
            SongSpec("All Water Goes Somewhere", 317)
        ]),
        AlbumSpec("Last Shift at the Comet", by: "Lark & Lantern", artwork: "Record2", order: 5, songs: [
            SongSpec("Refill at Midnight", 208), SongSpec("Counter Seat Seven", 190), SongSpec("Peach Pie for the Drummer", 234),
            SongSpec("Ellie Locks the Walk-In", 254), SongSpec("Cold Neon", 285), SongSpec("A Quarter in the Wurlitzer", 207),
            SongSpec("Daybreak at the Comet", 273)
        ]),
        AlbumSpec("Poppies in the Pavement", by: "Narra June", artwork: "Record3", order: 6, songs: [
            SongSpec("Wild Edges", 223), SongSpec("Red Petal Riot", 189), SongSpec("The Empty Corner Lot", 242),
            SongSpec("Saturday with a Spade", 217), SongSpec("Seed Money", 232), SongSpec("Every Crack a Window", 221),
            SongSpec("After the City Waters", 284)
        ]),
        AlbumSpec("Stillwater Study", by: "Milo Finch", artwork: "Record4", order: 7, songs: [
            SongSpec("Little Avalanche", 341), SongSpec("Jetty in the Mirror", 302), SongSpec("Waterline in Pencil", 287),
            SongSpec("A Canoe Without Oars", 329), SongSpec("The Mountain Doubles", 307), SongSpec("Black Spruce and Silence", 356),
            SongSpec("Stillwater at Five", 381)
        ]),
        AlbumSpec("Brass on Ninth", by: "The Pascoe Trio", artwork: "Record5", order: 8, songs: [
            SongSpec("Ninth Avenue Walkup", 306), SongSpec("A Kindly Blue Note", 296), SongSpec("Fifth Floor, No Elevator", 353),
            SongSpec("Thirty Cents for the A Train", 292), SongSpec("Riff for Ida", 321), SongSpec("Three Blocks of Sun", 276),
            SongSpec("The Trumpet on the Stairs", 405)
        ]),
        AlbumSpec("Orange Season", by: "Sola Reyes", artwork: "Record6", order: 9, songs: [
            SongSpec("Orange Peel Sonata", 216), SongSpec("Sun in a Paper Bag", 203), SongSpec("Rinds on the Balcony", 209),
            SongSpec("Siesta for Two", 242), SongSpec("A Little More Cardamom", 187), SongSpec("What the Afternoon Kept", 231),
            SongSpec("The Last Clementine", 268)
        ]),
        AlbumSpec("A Train Through February", by: "Northbound Assembly", artwork: "Record7", order: 10, songs: [
            SongSpec("First Car North", 250), SongSpec("The Porter’s Lantern", 221), SongSpec("Red Engine in White Country", 286),
            SongSpec("Firewood at the Platform", 209), SongSpec("A Suitcase Full of Snow", 241), SongSpec("The Switchyard Sleeps", 265),
            SongSpec("Terminus at First Light", 313)
        ]),
        AlbumSpec("Lamps for Moths", by: "Willa Arcade", artwork: "Record8", order: 11, songs: [
            SongSpec("Porchlight Waltz", 276), SongSpec("Luna in the Hallway", 235), SongSpec("Frosted Bulb", 220),
            SongSpec("Noctuid", 213), SongSpec("Antennae in the Static", 297), SongSpec("Stay Near the Lamp", 245),
            SongSpec("Flight Into Morning", 319)
        ]),
        AlbumSpec("Soundings in Blue", by: "Tern Coast", artwork: "Record9", order: 12, songs: [
            SongSpec("Ripple One", 285), SongSpec("The Room Inside a Wave", 304), SongSpec("Under the Blue Buoy", 255),
            SongSpec("Circles Under Glass", 286), SongSpec("Undertow in Minor", 362), SongSpec("A Shape Below the Surface", 288),
            SongSpec("Rings to the Horizon", 319)
        ]),
        AlbumSpec("Parrot in the House", by: "Casa Miraflores", artwork: "Record10", order: 13, songs: [
            SongSpec("The Parrot Knows Our Names", 187), SongSpec("Saturday on the Veranda", 226), SongSpec("Banana Leaves and Tin", 204),
            SongSpec("The Song of the Tea Kettle", 199), SongSpec("Wake the Bougainvillea", 234), SongSpec("Why We Leave a Window Open", 247),
            SongSpec("Goodnight, Beatriz", 262)
        ]),
        AlbumSpec("Yellow Cabs, Violet Streets", by: "Sola Reyes", artwork: "Record11", order: 14, songs: [
            SongSpec("Third Fare Downtown", 199), SongSpec("Turn Left at Delancey", 230), SongSpec("These Streetlights Blink", 211),
            SongSpec("Violet in the Rearview", 276), SongSpec("An Address on a Receipt", 233), SongSpec("Late Meter", 193),
            SongSpec("Please Drop Me Here", 255)
        ]),
        AlbumSpec("Red Clay Radio", by: "Narra June", artwork: "Record12", order: 15, songs: [
            SongSpec("Broadcast from Red Mesa", 245), SongSpec("Lizard Crossing", 208), SongSpec("Signal Through the Canyon", 240),
            SongSpec("Sandstone Before Rain", 270), SongSpec("Nine Miles of Switchback", 215), SongSpec("The Air Has Turned to Copper", 248),
            SongSpec("Signing Off at Sunset", 302)
        ]),
        AlbumSpec("Low Tide Letters", by: "Tern Coast", artwork: "Record13", order: 16, songs: [
            SongSpec("Postcard from an Anchorage", 226), SongSpec("Hoist the Lateen", 193), SongSpec("The Jetty at Noon", 248),
            SongSpec("A Small Sail Out of Sight", 269), SongSpec("Names for the Wind", 241), SongSpec("Lantern on the Stern", 257),
            SongSpec("The Letter Comes Ashore", 307)
        ]),
        AlbumSpec("Piano for an Empty Room", by: "Elio March", artwork: "Record14", order: 17, songs: [
            SongSpec("Leave the Lid Up", 274), SongSpec("Dust on Middle C", 261), SongSpec("A Pedal for the Rain", 325),
            SongSpec("One Chair in the Hall", 247), SongSpec("The Upright’s Broken Wheel", 284), SongSpec("Prelude for an Open Door", 350),
            SongSpec("The Wood Remembers", 303)
        ]),
        AlbumSpec("Goldfish Cinema", by: "Willa Arcade", artwork: "Record15", order: 18, songs: [
            SongSpec("Matinee in the Fishbowl", 238), SongSpec("Bubbles in Technicolor", 219), SongSpec("The Palace Projectionist", 252),
            SongSpec("All the Seats Face the Tank", 289), SongSpec("Balcony for One", 191), SongSpec("Everyone Waits for the Goldfish", 234),
            SongSpec("The Long Way Around the Bowl", 303)
        ]),
        AlbumSpec("All the Windows Lit", by: "Night Market Transit", artwork: "Record16", order: 19, songs: [
            SongSpec("Moon over the Monorail", 255), SongSpec("Last Service to River Quay", 271), SongSpec("Slippers on the Fire Escape", 239),
            SongSpec("Fifteen Flights to the Roof", 264), SongSpec("Sodium Lights in the Rain", 286), SongSpec("Night Bus to the Observatory", 275),
            SongSpec("One Window Still Awake", 332)
        ])
    ]

    private static let showSpecs: [ShowSpec] = [
        ShowSpec("Field Guide to the Dark", artwork: "Cover4", episodes: [
            (9, "An Alphabet of Animal Tracks", 2, 2_109, nil, nil),
            (10, "Where the Owls Nest", 7, 2_510, nil, nil),
            (11, "The Quiet Side of the Hill", 13, 2_171, nil, nil),
            (12, "A Census of Fireflies", 19, 2_430, nil, nil),
            (13, "The Last Weather Station", 25, 2_310, "weather-station", true),
            (14, "Moss and Moonlight", 33, 2_682, "moss-and-moonlight", true),
            (15, "The Forest at First Frost", 39, 2_830, nil, nil)
        ]),
        ShowSpec("Signals After Sundown", artwork: "Cover5", episodes: [
            (5, "A Receiver in the Attic", 3, 1_836, nil, nil),
            (6, "Why the Horizon Hums", 8, 2_019, nil, nil),
            (7, "No Address for a Comet", 15, 2_491, nil, nil),
            (8, "How to Read a Star Map", 22, 1_964, "star-map", false),
            (9, "The Meteor That Took Its Time", 29, 2_144, nil, nil),
            (10, "Finding North with a Wristwatch", 36, 2_317, nil, nil),
            (11, "A Signal from Europa", 42, 2_642, nil, nil)
        ]),
        ShowSpec("Room Tone", artwork: "Spoken1", episodes: [
            (1, "Please Hold for Silence", 1, 1_541, nil, nil),
            (2, "Stairwell Choir", 9, 2_066, nil, nil),
            (3, "The Trouble with Wooden Floors", 16, 1_627, nil, nil),
            (4, "A Bell Behind the Wall", 23, 2_244, nil, nil),
            (5, "Recording the Empty Theater", 30, 2_008, nil, nil),
            (6, "An Archive of Outgoing Calls", 34, 1_714, nil, nil),
            (7, "When the Tape Runs Out", 40, 2_381, nil, nil)
        ]),
        ShowSpec("Small Green Hours", artwork: "Spoken2", episodes: [
            (1, "A Fern for the Landing", 4, 1_984, nil, nil),
            (2, "The Garden Under the Stairs", 10, 1_763, nil, nil),
            (3, "What the Rain Barrel Holds", 17, 2_296, nil, nil),
            (4, "A Field Guide to Sidewalk Weeds", 24, 2_066, nil, nil),
            (5, "The Neighbor with Seventeen Orchids", 28, 2_365, nil, nil),
            (6, "An Olive Tree on the Bus", 37, 2_199, nil, nil),
            (7, "How the Fern Unfurls", 41, 2_585, nil, nil)
        ]),
        ShowSpec("Market at First Light", artwork: "Spoken3", episodes: [
            (1, "The Stall with No Sign", 5, 2_152, nil, nil),
            (2, "One Apricot at a Time", 11, 2_311, nil, nil),
            (3, "The Spice Scale and the Postcard", 14, 2_564, nil, nil),
            (4, "Who Makes the Baskets?", 20, 1_891, nil, nil),
            (5, "Before the Flower Trucks Arrive", 26, 2_397, nil, nil),
            (6, "Fish on Ice, Coffee in Paper", 31, 2_083, nil, nil),
            (7, "A Year of Tangerines", 38, 2_717, nil, nil)
        ]),
        ShowSpec("The Unquiet Orbit", artwork: "Spoken4", episodes: [
            (1, "When a Planet Wobbles", 6, 2_610, nil, nil),
            (2, "The Particular Shape of Saturn", 12, 2_546, nil, nil),
            (3, "The Smallest Moon in the Room", 18, 2_174, nil, nil),
            (4, "How to Lose an Asteroid", 21, 2_743, nil, nil),
            (5, "Draw a Circle Around Jupiter", 27, 2_261, nil, nil),
            (6, "A Season That Lasts Forty Years", 32, 2_660, nil, nil),
            (7, "What Fell Through the Rings", 35, 2_994, nil, nil)
        ])
    ]
}
