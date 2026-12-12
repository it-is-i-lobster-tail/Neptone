import Foundation

enum MockLibrary {
    static let nightOrchard = MediaItem(
        id: "night-orchard",
        title: "The Night Orchard",
        subtitle: "Mara Vale · Read by Rowan Hart",
        artwork: "NightOrchardSquare",
        wideArtwork: "NightOrchard",
        kind: .audiobooks,
        duration: 17_340,
        chapters: [
            Chapter(id: "1", title: "The Letter", start: 0),
            Chapter(id: "2", title: "The Ridge Road", start: 3_120),
            Chapter(id: "3", title: "An Evening at Lowmere", start: 5_730),
            Chapter(id: "4", title: "Light in the Orchard", start: 8_280),
            Chapter(id: "5", title: "The First Frost", start: 11_220),
            Chapter(id: "6", title: "What the Trees Remember", start: 14_380)
        ],
        creator: "Mara Vale",
        releaseOrder: 12,
        isNew: true
    )

    static let nightOrchardResumePosition: TimeInterval = 9_240

    static let glassGarden = MediaItem(
        id: "glass-garden",
        title: "The Keeper of the Glass Garden",
        subtitle: "Jules Arden · Read by Noor Ellis",
        artwork: "Cover6",
        kind: .audiobooks,
        duration: 12_680,
        chapters: [
            Chapter(id: "1", title: "A Key of Green Glass", start: 0),
            Chapter(id: "2", title: "The Rain House", start: 2_850),
            Chapter(id: "3", title: "An Unlikely Winter", start: 6_430),
            Chapter(id: "4", title: "Under the Bell Jar", start: 9_720)
        ],
        creator: "Jules Arden",
        collectionTitle: "The Glass Garden Chronicles",
        number: 1,
        releaseOrder: 2
    )

    static let riverRoad = MediaItem(
        id: "river-road",
        title: "River Road",
        subtitle: "Juniper & Ash · Field Notes",
        artwork: "Cover1",
        kind: .music,
        duration: 234,
        creator: "Juniper & Ash",
        collectionTitle: "Field Notes",
        number: 1,
        releaseOrder: 101
    )

    static let emberSong = MediaItem(
        id: "ember-song",
        title: "Ember Song",
        subtitle: "Lark & Lantern · The Long Way Home",
        artwork: "Cover2",
        kind: .music,
        duration: 269,
        creator: "Lark & Lantern",
        collectionTitle: "The Long Way Home",
        number: 1,
        releaseOrder: 201
    )

    static let blueHour = MediaItem(
        id: "blue-hour",
        title: "Blue Hour",
        subtitle: "Milo Finch · Rooms for Weather",
        artwork: "Cover3",
        kind: .music,
        duration: 312,
        creator: "Milo Finch",
        collectionTitle: "Rooms for Weather",
        number: 1,
        releaseOrder: 301
    )

    static let smallHours = MediaItem(
        id: "small-hours",
        title: "The Small Hours",
        subtitle: "Juniper & Ash · Field Notes",
        artwork: "Cover1",
        kind: .music,
        duration: 198,
        creator: "Juniper & Ash",
        collectionTitle: "Field Notes",
        number: 2,
        releaseOrder: 102
    )

    static let mossAndMoonlight = MediaItem(
        id: "moss-and-moonlight",
        title: "Moss and Moonlight",
        subtitle: "Field Guide to the Dark · Episode 14",
        artwork: "Cover4",
        kind: .podcasts,
        duration: 2_682,
        creator: "Field Guide to the Dark",
        number: 14,
        releaseOrder: 33,
        isNew: true
    )

    static let starMap = MediaItem(
        id: "star-map",
        title: "How to Read a Star Map",
        subtitle: "Signals After Sundown · Episode 8",
        artwork: "Cover5",
        kind: .podcasts,
        duration: 1_964,
        creator: "Signals After Sundown",
        number: 8,
        releaseOrder: 22
    )

    static let weatherStation = MediaItem(
        id: "weather-station",
        title: "The Last Weather Station",
        subtitle: "Field Guide to the Dark · Episode 13",
        artwork: "Cover4",
        kind: .podcasts,
        duration: 2_310,
        creator: "Field Guide to the Dark",
        number: 13,
        releaseOrder: 25,
        isNew: true
    )

    static let items = [
        riverRoad, emberSong, blueHour, smallHours,
        mossAndMoonlight, starMap, weatherStation,
        nightOrchard, glassGarden
    ] + additionalSongs + additionalEpisodes + additionalBooks
}
