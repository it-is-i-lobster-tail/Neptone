import Foundation
import Testing
@testable import Neptone

@Suite("MediaItem adapters")
struct AdapterTests {
    @Test func trackMapsToMusicItem() throws {
        let track = try #require(MockCatalog.tracks.first { $0.id == "tr_river-road" })
        let item = MediaItem(track)
        #expect(item.kind == .music)
        #expect(item.ref == MediaRef(.music, "tr_river-road"))
        #expect(item.subtitle == "Juniper & Ash · Field Notes")
        #expect(item.collectionTitle == "Field Notes")
        #expect(item.duration == track.duration)
        #expect(item.artwork == track.artwork)
    }

    @Test func episodeSubtitleIncludesNumber() throws {
        let episode = try #require(MockCatalog.episodes.first { $0.number > 0 })
        let item = MediaItem(episode)
        #expect(item.kind == .podcasts)
        #expect(item.kind.isSpokenAudio)
        #expect(item.subtitle == "\(episode.showTitle) · Episode \(episode.number)")
        var unnumbered = episode
        unnumbered.number = 0
        #expect(MediaItem(unnumbered).subtitle == episode.showTitle)
    }

    @Test func bookCarriesChaptersAndNarrators() throws {
        let book = try #require(MockCatalog.books.first { $0.id == MockCatalog.nightOrchardID })
        let item = MediaItem(book)
        #expect(item.kind == .audiobooks)
        #expect(item.chapters == book.chapters)
        #expect(item.creator == book.authors.first)
        #expect(item.subtitle.contains("Read by") == !book.narrators.isEmpty)
    }

    @Test func missingArtworkUsesPlaceholder() {
        var track = Fixtures.track("tr_x")
        track.artwork = nil
        #expect(MediaItem(track).artwork == MediaItem.placeholderArtwork)
    }

    @Test func demoArtworkResolvesToBundledAssets() {
        let resolver = DemoArtworkResolver()
        for track in MockCatalog.tracks.prefix(10) {
            if let artwork = track.artwork {
                #expect(resolver.bundledAssetName(for: artwork) != nil)
            }
        }
        #expect(resolver.bundledAssetName(for: ArtworkRef(contentHash: "sha256:00")) == nil)
    }

    @Test func artworkCacheRejectsMismatchedContent() async throws {
        let cache = ArtworkCache(directory: DownloadFixtures.temporaryDirectory())
        let data = Data("png bytes".utf8)
        let ref = ArtworkRef(contentHash: ContentDigest.sha256(data))
        #expect(try cache.store(data, for: ref))
        #expect(await cache.cachedImageData(for: ref) == data)
        let wrong = ArtworkRef(contentHash: ContentDigest.sha256(Data("other".utf8)))
        #expect(try cache.store(data, for: wrong) == false)
        #expect(await cache.cachedImageData(for: wrong) == nil)
    }
}
