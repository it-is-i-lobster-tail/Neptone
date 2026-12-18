import Foundation
import Testing
@testable import Neptone

/// The Settings restyle must not change what is stored or under which keys: per-kind
/// cellular/Wi-Fi choices and per-kind quality keep persisting as before.
@MainActor
struct SettingsStorageKeyTests {
    /// The stored keys of `DownloadSettings` as of 9b39405 (DownloadModels.swift:210-231).
    @Test func downloadSettingsKeysAreUnchanged() throws {
        let data = try JSONEncoder().encode(DownloadSettings())
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let golden: Set<String> = [
            "storageCapBytes",
            "musicProfile", "podcastProfile", "audiobookProfile",
            "musicOverCellular", "podcastsOverCellular", "audiobooksOverCellular",
            "musicCellularProfile", "podcastCellularProfile", "audiobookCellularProfile",
            "autoDownloadNewEpisodes", "autoDownloadExcludedShows", "profileChoices",
        ]
        #expect(Set(json.keys) == golden)
    }

    @Test func profileKeysAreUnchanged() {
        let expected: [(MediaKind, String)] = [(.music, "music"), (.podcasts, "podcasts"), (.audiobooks, "audiobooks")]
        for (kind, key) in expected {
            #expect(DownloadSettings.profileKey(for: kind, onCellular: false) == key)
            #expect(DownloadSettings.profileKey(for: kind, onCellular: true) == "cellular." + key)
        }
    }

    @Test(arguments: MediaKind.allCases)
    func perKindChoicesRoundTrip(kind: MediaKind) throws {
        let database = try AppDatabase.inMemory()

        var downloads = DownloadSettings()
        downloads[keyPath: DownloadSettings.overCellularKeyPath(for: kind)] = true
        downloads[keyPath: DownloadSettings.qualityKeyPath(for: kind, onCellular: false)] = .original
        downloads[keyPath: DownloadSettings.qualityKeyPath(for: kind, onCellular: true)] = .high
        downloads.profileChoices[DownloadSettings.profileKey(for: kind, onCellular: true)] = AudioProfile("128")
        try database.setCodable(downloads, for: .downloadSettings)
        #expect(try database.codable(DownloadSettings.self, for: .downloadSettings) == downloads)

        var playback = PlaybackQuality()
        playback[kind].wifi = .high
        playback[kind].cellular = .low
        playback[kind].wifiProfile = AudioProfile("192")
        playback[kind].cellularProfile = AudioProfile("64")
        try database.setCodable(playback, for: .playbackQuality)
        #expect(try database.codable(PlaybackQuality.self, for: .playbackQuality) == playback)
    }

    @Test(arguments: MediaKind.allCases)
    func modelPersistsOnlyTheChangedKind(kind: MediaKind) async throws {
        let harness = try DownloadHarness(content: [:])
        let manager = harness.manager
        let model = DownloadsModel()
        await model.bind(manager)

        model.update { $0[keyPath: DownloadSettings.overCellularKeyPath(for: kind)] = true }
        model.update { $0[keyPath: DownloadSettings.qualityKeyPath(for: kind, onCellular: false)] = .original }
        model.update { $0[keyPath: DownloadSettings.qualityKeyPath(for: kind, onCellular: true)] = .high }
        let expected = model.settings
        let saved = await harness.waitFor { await manager.settings() == expected }
        #expect(saved, "the model's changes reach the store")

        let stored = try #require(try harness.database.codable(DownloadSettings.self, for: .downloadSettings))
        let defaults = DownloadSettings()
        for other in MediaKind.allCases {
            #expect(stored.downloadsOverCellular(other) == (other == kind))
            #expect(stored.quality(for: other, onCellular: false) == (other == kind ? .original : defaults.quality(for: other, onCellular: false)))
            #expect(stored.quality(for: other, onCellular: true) == (other == kind ? .high : defaults.quality(for: other, onCellular: true)))
        }
    }
}
