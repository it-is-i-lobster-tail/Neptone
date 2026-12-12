import Foundation

extension MockLibrary {
    static let additionalSongs: [MediaItem] = [
        songs("Field Notes", by: "Juniper & Ash", artwork: "Cover1", order: 1, startingAt: 3, tracks: [
            ("Copper Leaves", 215),
            ("The Fence at Alder Creek", 249),
            ("Pocket Full of Rain", 207),
            ("Stones in the Hem", 251),
            ("A Far Green Light", 289)
        ]),
        songs("The Long Way Home", by: "Lark & Lantern", artwork: "Cover2", order: 2, startingAt: 2, tracks: [
            ("Soft Shoulder", 190),
            ("The Orchard Turn", 230),
            ("Mile 103", 201),
            ("Two Pennies on the Dashboard", 236),
            ("Wind at the County Line", 274),
            ("Salt in the Glovebox", 212)
        ]),
        songs("Rooms for Weather", by: "Milo Finch", artwork: "Cover3", order: 3, startingAt: 2, tracks: [
            ("Kitchen Fog", 176),
            ("A Curtain in August", 243),
            ("The Barometer Room", 219),
            ("Window Facing East", 288),
            ("Thunder Upstairs", 234),
            ("The Roof Between Storms", 321)
        ]),
        songs("Where the Herons Land", by: "Juniper & Ash", artwork: "Record1", order: 4, tracks: [
            ("The Evening Wades In", 275),
            ("Rookery", 199),
            ("Feathers on a Telephone Wire", 198),
            ("Bend in the Marsh", 231),
            ("Dusk in the Reeds", 277),
            ("The Heron Stays", 245),
            ("All Water Goes Somewhere", 317)
        ]),
        songs("Last Shift at the Comet", by: "Lark & Lantern", artwork: "Record2", order: 5, tracks: [
            ("Refill at Midnight", 208),
            ("Counter Seat Seven", 190),
            ("Peach Pie for the Drummer", 234),
            ("Ellie Locks the Walk-In", 254),
            ("Cold Neon", 285),
            ("A Quarter in the Wurlitzer", 207),
            ("Daybreak at the Comet", 273)
        ]),
        songs("Poppies in the Pavement", by: "Narra June", artwork: "Record3", order: 6, tracks: [
            ("Wild Edges", 223),
            ("Red Petal Riot", 189),
            ("The Empty Corner Lot", 242),
            ("Saturday with a Spade", 217),
            ("Seed Money", 232),
            ("Every Crack a Window", 221),
            ("After the City Waters", 284)
        ]),
        songs("Stillwater Study", by: "Milo Finch", artwork: "Record4", order: 7, tracks: [
            ("Little Avalanche", 341),
            ("Jetty in the Mirror", 302),
            ("Waterline in Pencil", 287),
            ("A Canoe Without Oars", 329),
            ("The Mountain Doubles", 307),
            ("Black Spruce and Silence", 356),
            ("Stillwater at Five", 381)
        ]),
        songs("Brass on Ninth", by: "The Pascoe Trio", artwork: "Record5", order: 8, tracks: [
            ("Ninth Avenue Walkup", 306),
            ("A Kindly Blue Note", 296),
            ("Fifth Floor, No Elevator", 353),
            ("Thirty Cents for the A Train", 292),
            ("Riff for Ida", 321),
            ("Three Blocks of Sun", 276),
            ("The Trumpet on the Stairs", 405)
        ]),
        songs("Orange Season", by: "Sola Reyes", artwork: "Record6", order: 9, tracks: [
            ("Orange Peel Sonata", 216),
            ("Sun in a Paper Bag", 203),
            ("Rinds on the Balcony", 209),
            ("Siesta for Two", 242),
            ("A Little More Cardamom", 187),
            ("What the Afternoon Kept", 231),
            ("The Last Clementine", 268)
        ]),
        songs("A Train Through February", by: "Northbound Assembly", artwork: "Record7", order: 10, tracks: [
            ("First Car North", 250),
            ("The Porter’s Lantern", 221),
            ("Red Engine in White Country", 286),
            ("Firewood at the Platform", 209),
            ("A Suitcase Full of Snow", 241),
            ("The Switchyard Sleeps", 265),
            ("Terminus at First Light", 313)
        ]),
        songs("Lamps for Moths", by: "Willa Arcade", artwork: "Record8", order: 11, tracks: [
            ("Porchlight Waltz", 276),
            ("Luna in the Hallway", 235),
            ("Frosted Bulb", 220),
            ("Noctuid", 213),
            ("Antennae in the Static", 297),
            ("Stay Near the Lamp", 245),
            ("Flight Into Morning", 319)
        ]),
        songs("Soundings in Blue", by: "Tern Coast", artwork: "Record9", order: 12, tracks: [
            ("Ripple One", 285),
            ("The Room Inside a Wave", 304),
            ("Under the Blue Buoy", 255),
            ("Circles Under Glass", 286),
            ("Undertow in Minor", 362),
            ("A Shape Below the Surface", 288),
            ("Rings to the Horizon", 319)
        ]),
        songs("Parrot in the House", by: "Casa Miraflores", artwork: "Record10", order: 13, tracks: [
            ("The Parrot Knows Our Names", 187),
            ("Saturday on the Veranda", 226),
            ("Banana Leaves and Tin", 204),
            ("The Song of the Tea Kettle", 199),
            ("Wake the Bougainvillea", 234),
            ("Why We Leave a Window Open", 247),
            ("Goodnight, Beatriz", 262)
        ]),
        songs("Yellow Cabs, Violet Streets", by: "Sola Reyes", artwork: "Record11", order: 14, tracks: [
            ("Third Fare Downtown", 199),
            ("Turn Left at Delancey", 230),
            ("These Streetlights Blink", 211),
            ("Violet in the Rearview", 276),
            ("An Address on a Receipt", 233),
            ("Late Meter", 193),
            ("Please Drop Me Here", 255)
        ]),
        songs("Red Clay Radio", by: "Narra June", artwork: "Record12", order: 15, tracks: [
            ("Broadcast from Red Mesa", 245),
            ("Lizard Crossing", 208),
            ("Signal Through the Canyon", 240),
            ("Sandstone Before Rain", 270),
            ("Nine Miles of Switchback", 215),
            ("The Air Has Turned to Copper", 248),
            ("Signing Off at Sunset", 302)
        ]),
        songs("Low Tide Letters", by: "Tern Coast", artwork: "Record13", order: 16, tracks: [
            ("Postcard from an Anchorage", 226),
            ("Hoist the Lateen", 193),
            ("The Jetty at Noon", 248),
            ("A Small Sail Out of Sight", 269),
            ("Names for the Wind", 241),
            ("Lantern on the Stern", 257),
            ("The Letter Comes Ashore", 307)
        ]),
        songs("Piano for an Empty Room", by: "Elio March", artwork: "Record14", order: 17, tracks: [
            ("Leave the Lid Up", 274),
            ("Dust on Middle C", 261),
            ("A Pedal for the Rain", 325),
            ("One Chair in the Hall", 247),
            ("The Upright’s Broken Wheel", 284),
            ("Prelude for an Open Door", 350),
            ("The Wood Remembers", 303)
        ]),
        songs("Goldfish Cinema", by: "Willa Arcade", artwork: "Record15", order: 18, tracks: [
            ("Matinee in the Fishbowl", 238),
            ("Bubbles in Technicolor", 219),
            ("The Palace Projectionist", 252),
            ("All the Seats Face the Tank", 289),
            ("Balcony for One", 191),
            ("Everyone Waits for the Goldfish", 234),
            ("The Long Way Around the Bowl", 303)
        ]),
        songs("All the Windows Lit", by: "Night Market Transit", artwork: "Record16", order: 19, tracks: [
            ("Moon over the Monorail", 255),
            ("Last Service to River Quay", 271),
            ("Slippers on the Fire Escape", 239),
            ("Fifteen Flights to the Roof", 264),
            ("Sodium Lights in the Rain", 286),
            ("Night Bus to the Observatory", 275),
            ("One Window Still Awake", 332)
        ])
    ].flatMap { $0 }

    static let lanternRadioPlaylist = playlist("lantern-radio", title: "Lantern Radio", tracks: [
        "River Road", "Ember Song", "The Small Hours", "Counter Seat Seven",
        "The Heron Stays", "Sandstone Before Rain", "The Orchard Turn"
    ])

    static let playlists: [MusicPlaylist] = [
        lanternRadioPlaylist,
        playlist("slow-morning", title: "Slow Morning", tracks: [
            "Orange Peel Sonata", "Kitchen Fog", "Dust on Middle C", "Rookery",
            "Saturday on the Veranda", "Sun in a Paper Bag", "Stillwater at Five"
        ]),
        playlist("last-train", title: "Last Train Out", tracks: [
            "First Car North", "Third Fare Downtown", "Last Service to River Quay", "The Switchyard Sleeps",
            "Fifth Floor, No Elevator", "Please Drop Me Here", "Terminus at First Light"
        ]),
        playlist("blue-hour", title: "The Blue Hour", tracks: [
            "Blue Hour", "A Kindly Blue Note", "Ripple One", "Luna in the Hallway",
            "A Small Sail Out of Sight", "The Mountain Doubles", "One Window Still Awake"
        ]),
        playlist("windows-down", title: "Windows Down", tracks: [
            "Red Petal Riot", "Lizard Crossing", "Three Blocks of Sun", "The Parrot Knows Our Names",
            "Hoist the Lateen", "Soft Shoulder", "Feathers on a Telephone Wire"
        ]),
        playlist("lights-low", title: "Lights Low", tracks: [
            "Porchlight Waltz", "A Curtain in August", "Balcony for One", "Cold Neon",
            "A Pedal for the Rain", "Circles Under Glass", "Flight Into Morning"
        ])
    ]

    private static func songs(
        _ album: String,
        by artist: String,
        artwork: String,
        order: Int,
        startingAt firstTrack: Int = 1,
        tracks: [(title: String, duration: TimeInterval)]
    ) -> [MediaItem] {
        tracks.enumerated().map { offset, track in
            let number = firstTrack + offset
            return MediaItem(
                id: "album-\(order)-track-\(number)",
                title: track.title,
                subtitle: "\(artist) · \(album)",
                artwork: artwork,
                kind: .music,
                duration: track.duration,
                creator: artist,
                collectionTitle: album,
                number: number,
                releaseOrder: order * 100 + number
            )
        }
    }

    private static func playlist(_ id: String, title: String, tracks: [String]) -> MusicPlaylist {
        MusicPlaylist(
            id: id,
            title: title,
            items: tracks.compactMap { title in items.first { $0.kind == .music && $0.title == title } }
        )
    }
}
