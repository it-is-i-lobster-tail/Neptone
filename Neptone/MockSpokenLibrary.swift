import Foundation

extension MockLibrary {
    static let recentChannels = [
        "Signals After Sundown",
        "Field Guide to the Dark",
        "Market at First Light",
        "Room Tone",
        "The Unquiet Orbit",
        "Small Green Hours"
    ]

    static let additionalEpisodes: [MediaItem] = [
        episodes("Field Guide to the Dark", artwork: "Cover4", episodes: [
            (9, "An Alphabet of Animal Tracks", 2, 2_109),
            (10, "Where the Owls Nest", 7, 2_510),
            (11, "The Quiet Side of the Hill", 13, 2_171),
            (12, "A Census of Fireflies", 19, 2_430),
            (15, "The Forest at First Frost", 39, 2_830)
        ]),
        episodes("Signals After Sundown", artwork: "Cover5", episodes: [
            (5, "A Receiver in the Attic", 3, 1_836),
            (6, "Why the Horizon Hums", 8, 2_019),
            (7, "No Address for a Comet", 15, 2_491),
            (9, "The Meteor That Took Its Time", 29, 2_144),
            (10, "Finding North with a Wristwatch", 36, 2_317),
            (11, "A Signal from Europa", 42, 2_642)
        ]),
        episodes("Room Tone", artwork: "Spoken1", episodes: [
            (1, "Please Hold for Silence", 1, 1_541),
            (2, "Stairwell Choir", 9, 2_066),
            (3, "The Trouble with Wooden Floors", 16, 1_627),
            (4, "A Bell Behind the Wall", 23, 2_244),
            (5, "Recording the Empty Theater", 30, 2_008),
            (6, "An Archive of Outgoing Calls", 34, 1_714),
            (7, "When the Tape Runs Out", 40, 2_381)
        ]),
        episodes("Small Green Hours", artwork: "Spoken2", episodes: [
            (1, "A Fern for the Landing", 4, 1_984),
            (2, "The Garden Under the Stairs", 10, 1_763),
            (3, "What the Rain Barrel Holds", 17, 2_296),
            (4, "A Field Guide to Sidewalk Weeds", 24, 2_066),
            (5, "The Neighbor with Seventeen Orchids", 28, 2_365),
            (6, "An Olive Tree on the Bus", 37, 2_199),
            (7, "How the Fern Unfurls", 41, 2_585)
        ]),
        episodes("Market at First Light", artwork: "Spoken3", episodes: [
            (1, "The Stall with No Sign", 5, 2_152),
            (2, "One Apricot at a Time", 11, 2_311),
            (3, "The Spice Scale and the Postcard", 14, 2_564),
            (4, "Who Makes the Baskets?", 20, 1_891),
            (5, "Before the Flower Trucks Arrive", 26, 2_397),
            (6, "Fish on Ice, Coffee in Paper", 31, 2_083),
            (7, "A Year of Tangerines", 38, 2_717)
        ]),
        episodes("The Unquiet Orbit", artwork: "Spoken4", episodes: [
            (1, "When a Planet Wobbles", 6, 2_610),
            (2, "The Particular Shape of Saturn", 12, 2_546),
            (3, "The Smallest Moon in the Room", 18, 2_174),
            (4, "How to Lose an Asteroid", 21, 2_743),
            (5, "Draw a Circle Around Jupiter", 27, 2_261),
            (6, "A Season That Lasts Forty Years", 32, 2_660),
            (7, "What Fell Through the Rings", 35, 2_994)
        ])
    ].flatMap { $0 }

    static let additionalBooks: [MediaItem] = [
        book("quiet-point", title: "The Lighthouse at Quiet Point", by: "Mara Vale", readBy: "Rowan Hart",
             artwork: "Spoken5", series: "The North Coast Books", volume: 1, order: 3, chapters: [
                ("The Lamp Log", 2_590), ("A Boat Against the Tide", 3_360), ("Fog on the Stairs", 2_450),
                ("An Hour Before Morning", 3_070), ("The New Keeper", 2_790)
             ]),
        book("fox-at-low-water", title: "The Fox at Low Water", by: "Mara Vale", readBy: "Rowan Hart",
             artwork: "Spoken6", series: "The North Coast Books", volume: 2, order: 11, chapters: [
                ("Tracks Across the Causeway", 2_310), ("The Sandglass", 2_070), ("Men Who Wait for Water", 3_038),
                ("A Quick White Shape", 2_733), ("The Far Side of the Tide", 3_570)
             ]),
        book("borrowed-lights", title: "A Sky of Borrowed Lights", by: "Celia Voss", readBy: "Asha Quinn",
             artwork: "Spoken7", series: "Latitude Letters", volume: 2, order: 14, chapters: [
                ("The Blue Bus North", 2_574), ("Station Thirteen", 2_660), ("A Sky Full of Weather", 3_408),
                ("The Debt of Light", 3_820), ("Letters from the Dark", 2_875)
             ]),
        book("gate-through-roses", title: "A Gate Through the Roses", by: "Jules Arden", readBy: "Noor Ellis",
             artwork: "Spoken8", series: "The Glass Garden Chronicles", volume: 2, order: 13, chapters: [
                ("Pruning Season", 2_720), ("The Cracked Hinge", 3_164), ("A Room on the Far Side", 2_898),
                ("The Root That Would Not Die", 3_425), ("The Unguarded Gate", 3_294)
             ]),
        book("brindle-lane", title: "The Locksmith of Brindle Lane", by: "Keon Bell", readBy: "Imani Rivers",
             artwork: "Spoken9", series: "The Brass Atlas", volume: 1, order: 1, chapters: [
                ("A Key in the Post", 2_106), ("Behind the Window Display", 2_590), ("No Lock on the Bridge", 3_064),
                ("A City Behind the Door", 3_500), ("The Fifth Tumbler", 2_873)
             ]),
        book("lavender-keep", title: "Lavender Keep", by: "Jules Arden", readBy: "Elsie Shaw",
             artwork: "Spoken10", order: 9, chapters: [
                ("Hedgerow in Bloom", 2_118), ("A Supper for Nobody", 2_541), ("The East Tower", 2_997),
                ("Oil of Lavender", 3_094), ("The Doors Stay Open", 2_870)
             ]),
        book("lost-sundays", title: "The Railway of Lost Sundays", by: "Celia Voss", readBy: "Daniel Tan",
             artwork: "Spoken11", order: 8, chapters: [
                ("A Ticket Dated Tomorrow", 2_356), ("Timetable for a Holiday", 3_112), ("The Station Without a Name", 2_960),
                ("Sundays at Mile Zero", 3_876), ("Arrival Before Departure", 2_728)
             ]),
        book("measure-of-redwoods", title: "The Measure of the Redwoods", by: "Celia Voss", readBy: "Asha Quinn",
             artwork: "Spoken12", series: "Latitude Letters", volume: 1, order: 4, chapters: [
                ("The Surveyor’s Daughter", 2_511), ("The Rope Ladder", 2_430), ("A Map of the Canopy", 3_186),
                ("People Who Count Rings", 2_907), ("A Write-Up for the Forest", 3_218)
             ]),
        book("balloon-for-morning", title: "A Balloon for Morning", by: "Nella Rowan", readBy: "Imogen Roth",
             artwork: "Spoken13", order: 10, chapters: [
                ("The Envelope", 1_940), ("Gasworks at Dawn", 2_274), ("Over the Beck", 2_176),
                ("The Village Below", 2_590), ("An Early Landing", 2_980)
             ]),
        book("whale-inside-map", title: "The Whale Inside the Map", by: "Keon Bell", readBy: "Imani Rivers",
             artwork: "Spoken14", series: "The Brass Atlas", volume: 2, order: 6, chapters: [
                ("Soundings Off the Cape", 2_172), ("The Fold in the Chart", 2_790), ("Inside the Whale Road", 2_849),
                ("An Island That Sings", 3_620), ("Pencil Marks at Sea", 2_950)
             ]),
        book("marlow-crossing", title: "The Bakery at Marlow Crossing", by: "Nella Rowan", readBy: "Imogen Roth",
             artwork: "Spoken15", order: 5, chapters: [
                ("A Sack of Rye", 2_190), ("The Counter at Six", 2_588), ("Loaves for the Crossing", 2_749),
                ("Who Keeps the Starter?", 2_307), ("A Light in the Bakery", 3_009)
             ]),
        book("raven-longitude", title: "A Raven Called Longitude", by: "Keon Bell", readBy: "Imani Rivers",
             artwork: "Spoken16", series: "The Brass Atlas", volume: 3, order: 7, chapters: [
                ("Beak Marks on the Compass", 2_416), ("Wing Over the Canal", 2_398), ("The Brass Meridian", 2_887),
                ("A Country in the West", 3_413), ("Though the Map Is Finished", 3_107)
             ])
    ]

    private static func episodes(
        _ channel: String,
        artwork: String,
        episodes: [(number: Int, title: String, order: Int, duration: TimeInterval)]
    ) -> [MediaItem] {
        episodes.map { episode in
            MediaItem(
                id: "\(artwork.lowercased())-episode-\(episode.number)",
                title: episode.title,
                subtitle: "\(channel) · Episode \(episode.number)",
                artwork: artwork,
                kind: .podcasts,
                duration: episode.duration,
                creator: channel,
                number: episode.number,
                releaseOrder: episode.order,
                isNew: episode.order >= 25
            )
        }
    }

    private static func book(
        _ id: String,
        title: String,
        by author: String,
        readBy narrator: String,
        artwork: String,
        series: String? = nil,
        volume: Int = 0,
        order: Int,
        chapters: [(title: String, duration: TimeInterval)]
    ) -> MediaItem {
        var duration: TimeInterval = 0
        let timeline = chapters.enumerated().map { offset, chapter in
            let start = duration
            duration += chapter.duration
            return Chapter(id: String(offset + 1), title: chapter.title, start: start)
        }

        return MediaItem(
            id: id,
            title: title,
            subtitle: "\(author) · Read by \(narrator)",
            artwork: artwork,
            kind: .audiobooks,
            duration: duration,
            chapters: timeline,
            creator: author,
            collectionTitle: series,
            number: volume,
            releaseOrder: order,
            isNew: order >= 7
        )
    }
}
