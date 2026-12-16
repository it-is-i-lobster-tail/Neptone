import Foundation
import Testing
@testable import Neptone

@Suite("Podcast discovery")
@MainActor
struct PodcastSearchTests {
    @Test func followsOutrankDownloadsAndTheRemainingCatalog() {
        let followed = Show(id: "followed", title: "Followed", isFollowed: true)
        let other = Show(id: "other", title: "Other")
        let ordinary = Show(id: "ordinary", title: "Ordinary")
        let savedFromFollow = episode("followed-episode", show: followed)
        let savedFromOther = episode("other-episode", show: other)
        let hits: [CatalogHit] = [
            .show(ordinary), .episode(savedFromOther), .show(other),
            .episode(savedFromFollow), .show(followed), .episode(savedFromOther)
        ]

        let groups = PodcastSearchResults.rank(hits, shows: [followed, other, ordinary],
            episodes: [savedFromFollow, savedFromOther], downloaded: [savedFromOther.ref, savedFromFollow.ref])

        #expect(groups[.following] == [.episode(savedFromFollow), .show(followed)])
        #expect(groups[.downloaded] == [.episode(savedFromOther), .show(other)])
        #expect(groups[.catalog] == [.show(ordinary)])
    }

    @Test func directoryDropsDuplicateAndUnplayableFeeds() throws {
        let data = Data("""
            {"results":[
              {"collectionId":1,"collectionName":"The Diary Of A CEO","artistName":"DOAC","feedUrl":"https://example.com/doac"},
              {"collectionId":2,"collectionName":"Duplicate","feedUrl":"https://example.com/doac"},
              {"collectionId":3,"collectionName":"No feed"},
              {"collectionId":4,"collectionName":"Insecure","feedUrl":"http://example.com/insecure"}
            ]}
            """.utf8)
        let show = try #require(PodcastDirectory.decodeResults(data).first)
        #expect(show.title == "The Diary Of A CEO")
        #expect(show.matches("diary of a ceo"))
        #expect(try PodcastDirectory.decodeResults(data).map(\.id) == [1])
        #expect(try PublicPodcast.follows(in: JSONEncoder().encode([show])) == [show])
    }

    @Test func feedProvidesPlayableEpisodesWithStableLocalReferences() throws {
        let url = try #require(URL(string: "https://example.com/feed.xml"))
        let feed = Data("""
            <rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
              <item><title><![CDATA[First & best]]></title><guid>one</guid>
              <pubDate>Mon, 14 Dec 2026 06:00:00 -0000</pubDate>
              <itunes:duration>1:02:03</itunes:duration><enclosure url="/episode.mp3" type="audio/mpeg"/></item>
              <item><title>Duplicate</title><guid>one</guid><enclosure url="/second.mp3" type="audio/mpeg"/></item>
              <item><title>No metadata</title><guid>two</guid><enclosure url="/third.mp3" type="audio/mpeg"/></item>
              <item><title>Video</title><enclosure url="/video.mp4" type="video/mp4"/></item>
            </channel></rss>
            """.utf8)
        let episodes = try PublicPodcastFeed.parse(feed, baseURL: url)
        let artworkURL = try #require(URL(string: "https://example.com/cover.jpg"))
        let show = PublicPodcast(id: 1, title: "Show", publisher: "Publisher", feedURL: url, artworkURL: artworkURL)
        let episode = try #require(episodes.first)
        let item = episode.mediaItem(for: show)
        #expect(episodes.count == 2)
        #expect(item.title == "First & best")
        #expect(item.duration == 3723)
        #expect(try episode.publishedAt == Date.ISO8601FormatStyle().parse("2026-12-14T06:00:00Z"))
        #expect(episodes.last?.publishedAt == nil)
        #expect(episodes.last?.duration == 0)
        #expect(item.publicAudioURL?.absoluteString == "https://example.com/episode.mp3")
        #expect(item.publicArtworkURL == artworkURL)
        #expect(item.ref.isPublicPodcast)
        #expect(item.ref == episode.mediaItem(for: show).ref)
    }

    private func episode(_ id: String, show: Show) -> Episode {
        Episode(id: id, showID: show.id, showTitle: show.title, title: id,
                number: 1, publishedOrder: 1, duration: 60, audioVersion: "1", isNew: false)
    }
}
