import Foundation
import Testing
@testable import Neptone

/// Settings against the plan: per-kind streaming quality and the cellular rule, per-show
/// auto-download, storage per kind with Remove All, and sign-out erasing everything.
@Suite("Settings")
@MainActor
struct SettingsCompletenessTests {
    @Test func newDownloadDefaultsPreserveSavedChoices() throws {
        let defaults = DownloadSettings()
        #expect(defaults.profile(for: .music, onCellular: false) == AudioProfile("160"))
        #expect(defaults.profile(for: .audiobooks, onCellular: false) == AudioProfile("64"))
        #expect(defaults.profile(for: .podcasts, onCellular: false) == AudioProfile("32"))
        let saved = Data(#"{"musicProfile":"high","audiobookProfile":"standard"}"#.utf8)
        let restored = try JSONDecoder().decode(DownloadSettings.self, from: saved)
        #expect(restored.musicProfile == .high)
        #expect(restored.audiobookProfile == .standard)
    }

    @Test func olderSavedStreamingQualityAppliesToEveryKind() throws {
        let legacy = Data(#"{"wifi":"high","cellular":"low"}"#.utf8)
        let quality = try JSONDecoder().decode(PlaybackQuality.self, from: legacy)
        for kind in MediaKind.allCases {
            #expect(quality.quality(for: kind, onCellular: false) == .high)
            #expect(quality.quality(for: kind, onCellular: true) == .low)
        }
        #expect(quality.streamOnCellular)
        let roundTrip = try JSONDecoder().decode(PlaybackQuality.self, from: JSONEncoder().encode(quality))
        #expect(roundTrip == quality)
    }

    /// Download settings saved before the per-kind cellular choices.
    private struct LegacyDownloadSettings: Codable {
        var wifiOnly: Bool
        var musicProfile = AudioQuality.original
        var cellularProfile: AudioQuality
        var profileChoices: [String: AudioProfile] = [:]
    }

    @Test func olderDownloadSettingsBecomeEachKindsCellularChoice() async throws {
        let database = try AppDatabase.inMemory()
        try database.setCodable(LegacyDownloadSettings(wifiOnly: false, cellularProfile: .standard, profileChoices: ["cellular": AudioProfile("160"), "music": .flac]), for: .downloadSettings)
        let harness = try DownloadHarness(content: [:], database: database)
        let settings = await harness.manager.settings()
        for kind in MediaKind.allCases {
            #expect(settings.downloadsOverCellular(kind), "Wi-Fi Only was off: \(kind) downloads over cellular")
            #expect(settings.quality(for: kind, onCellular: true) == .standard)
        }
        #expect(settings.musicProfile == .original)
        #expect(settings.profileChoices == [
            "music": .flac, "cellular.music": AudioProfile("160"),
            // The old shared choice came from the music ladder: spoken kinds take the nearest of theirs.
            "cellular.podcasts": AudioProfile("64"), "cellular.audiobooks": AudioProfile("64")
        ])
        #expect(try JSONDecoder().decode(DownloadSettings.self, from: JSONEncoder().encode(settings)) == settings)

        try database.setCodable(LegacyDownloadSettings(wifiOnly: true, cellularProfile: .low), for: .downloadSettings)
        let wifiOnly = await harness.manager.settings()
        #expect(MediaKind.allCases.allSatisfy { !wifiOnly.downloadsOverCellular($0) && wifiOnly.quality(for: $0, onCellular: true) == .low })

        let fresh = DownloadSettings()
        #expect(MediaKind.allCases.allSatisfy { !fresh.downloadsOverCellular($0) }, "Wi-Fi only by default")
    }

    @Test func autoDownloadedEpisodesFollowThePodcastCellularSetting() async throws {
        let server = FakeNeptoneServer()
        let network = ManualNetworkMonitor(.cellular)
        let dependencies = try #require(AppDependencies.fakeServer(server, network: network))
        #expect(await dependencies.server?.refresh() == true)
        await server.follow(FakeNeptoneServer.showID)
        #expect(await dependencies.server?.refresh() == true)
        var settings = await dependencies.downloads.settings()
        settings.autoDownloadNewEpisodes = true
        settings.musicOverCellular = true
        await dependencies.downloads.updateSettings(settings)
        let episode = MediaRef(.podcasts, FakeNeptoneServer.id(0xE9))
        await server.putEpisode(episode.id, title: "Brand New", published: ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600)))
        #expect(await dependencies.server?.refresh() == true)
        func state() async -> DownloadState? { await dependencies.downloads.downloads().first { $0.ref == episode }?.state }
        #expect(await poll { await state() == .waitingForWiFi }, "podcasts are Wi-Fi only")

        settings.podcastsOverCellular = true
        await dependencies.downloads.updateSettings(settings)
        #expect(await poll { await state() == .completed }, "allowed on cellular, it downloads")
    }

    private func poll(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Writes settings after a delay that shrinks with each call, so unordered writes would
    /// land out of order.
    private actor SlowSettingsRepository: DownloadsRepository {
        private var stored = DownloadSettings()
        private var delay = 60
        private(set) var writes = 0
        func downloads() -> [DownloadRecord] { [] }
        nonisolated func updates() -> AsyncStream<Void> { AsyncStream { _ in } }
        func enqueue(_ request: DownloadRequest) {}
        func pause(_ ref: MediaRef) {}
        func resume(_ ref: MediaRef) {}
        func cancel(_ ref: MediaRef) {}
        func settings() -> DownloadSettings { stored }
        func updateSettings(_ settings: DownloadSettings) async {
            let wait = delay
            delay = max(0, delay - 15)
            try? await Task.sleep(for: .milliseconds(wait))
            stored = settings
            writes += 1
        }
        func removeAll() {}
    }

    @Test func rapidSettingsChangesAreStoredInOrderAndTheLastWins() async throws {
        let repository = SlowSettingsRepository()
        let model = DownloadsModel()
        await model.bind(repository)
        for on in [true, false, true, false, true] {
            model.update { $0.musicOverCellular = on }
        }
        model.update { $0.podcastsOverCellular = true }
        #expect(await poll { await repository.writes == 6 })
        let stored = await repository.settings()
        #expect(stored.musicOverCellular && stored.podcastsOverCellular, "the last change wins: \(stored)")
        await model.reload()
        #expect(model.settings == stored)
    }

    @Test func turningAutoDownloadBackOnSkipsEpisodesPublishedWhileItWasOff() async throws {
        let server = FakeNeptoneServer()
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi)))
        #expect(await dependencies.server?.refresh() == true)
        await server.follow(FakeNeptoneServer.showID)
        #expect(await dependencies.server?.refresh() == true)
        // An old checkpoint, as if it was turned off a while ago.
        let database = try #require((dependencies.syncIssues as? StoreSyncIssuesRepository)?.database)
        try database.setCodable(Date().addingTimeInterval(-5 * 86_400), for: .autoDownloadCheckpoint)
        await server.putEpisode(FakeNeptoneServer.id(0xE9), title: "While Off", published: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-86_400)))
        #expect(await dependencies.server?.refresh() == true)

        var settings = await dependencies.downloads.settings()
        settings.autoDownloadNewEpisodes = true
        await dependencies.downloads.updateSettings(settings)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await dependencies.downloads.downloads().isEmpty, "published while it was off")

        await server.putEpisode(FakeNeptoneServer.id(0xEA), title: "After", published: ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600)))
        #expect(await dependencies.server?.refresh() == true)
        #expect(await dependencies.downloads.downloads().map(\.ref) == [MediaRef(.podcasts, FakeNeptoneServer.id(0xEA))])
    }

    @Test func signOutForgetsAccountStateButKeepsQualityAndCellularChoices() throws {
        let database = try AppDatabase.inMemory()
        var settings = DownloadSettings()
        settings.musicProfile = .original
        settings.podcastsOverCellular = true
        settings.audiobookCellularProfile = .standard
        settings.autoDownloadNewEpisodes = true
        settings.autoDownloadExcludedShows = ["show-1"]
        settings.profileChoices["cellular.music"] = AudioProfile("160")
        try database.setCodable(settings, for: .downloadSettings)
        try database.setCodable(Date(), for: .autoDownloadCheckpoint)
        try database.setCodable(ServerReachability(lastAttempt: Date(), lastSuccess: Date(), failure: nil), for: .serverReachability)
        var quality = PlaybackQuality()
        quality.podcasts.cellular = .low
        try database.setCodable(quality, for: .playbackQuality)

        try database.eraseAccountContent()

        #expect(try database.value(for: .autoDownloadCheckpoint) == nil)
        #expect(try database.value(for: .serverReachability) == nil)
        var expected = settings
        expected.autoDownloadExcludedShows = []
        #expect(try database.codable(DownloadSettings.self, for: .downloadSettings) == expected)
        #expect(try database.codable(PlaybackQuality.self, for: .playbackQuality) == quality)
    }

    @Test func streamingQualityIsChosenPerKind() async throws {
        let server = FakeNeptoneServer()
        let network = ManualNetworkMonitor(.wifi)
        let database = try AppDatabase.inMemory()
        let dependencies = try #require(AppDependencies.fakeServer(server, network: network, database: database))
        #expect(await dependencies.server?.refresh() == true)
        var quality = PlaybackQuality()
        quality.music.wifi = .original
        quality.podcasts.wifi = .standard
        dependencies.streamingQuality.setQuality(quality)

        let track = await dependencies.sources.source(for: MediaRef(.music, FakeNeptoneServer.trackIDs[0]))
        #expect(track == .remote(MediaRef(.music, FakeNeptoneServer.trackIDs[0]), profile: .original))
        let episode = await dependencies.sources.source(for: MediaRef(.podcasts, FakeNeptoneServer.episodeIDs[0]))
        #expect(episode == .remote(MediaRef(.podcasts, FakeNeptoneServer.episodeIDs[0]), profile: AudioProfile("32")))
    }

    @Test func turningOffCellularStreamingStopsStreamsButNotDownloads() async throws {
        let server = FakeNeptoneServer()
        let network = ManualNetworkMonitor(.cellular)
        let dependencies = try #require(AppDependencies.fakeServer(server, network: network))
        #expect(await dependencies.server?.refresh() == true)
        var quality = PlaybackQuality()
        quality.streamOnCellular = false
        dependencies.streamingQuality.setQuality(quality)

        let ref = MediaRef(.music, FakeNeptoneServer.trackIDs[0])
        guard case .unavailable(let reason) = await dependencies.sources.source(for: ref) else {
            Issue.record("expected no stream on cellular")
            return
        }
        #expect(reason.contains("Settings › Streaming"))

        network.set(.wifi)
        #expect(await dependencies.sources.source(for: ref) == .remote(ref, profile: .original))
    }

    @Test func autoDownloadSkipsShowsTurnedOff() async throws {
        let server = FakeNeptoneServer()
        let dependencies = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi)))
        #expect(await dependencies.server?.refresh() == true)
        await server.follow(FakeNeptoneServer.showID)
        #expect(await dependencies.server?.refresh() == true)
        var settings = await dependencies.downloads.settings()
        settings.autoDownloadNewEpisodes = true
        settings.autoDownloadExcludedShows = [FakeNeptoneServer.showID]
        await dependencies.downloads.updateSettings(settings)
        await server.putEpisode(FakeNeptoneServer.id(0xE9), title: "Brand New", published: "2026-12-12T12:00:00Z")
        #expect(await dependencies.server?.refresh() == true)
        #expect(await dependencies.downloads.downloads().isEmpty, "the show is turned off")

        // Turned back on, the show's next new episode downloads.
        settings.autoDownloadExcludedShows = []
        await dependencies.downloads.updateSettings(settings)
        let later = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        await server.putEpisode(FakeNeptoneServer.id(0xEA), title: "Newer Still", published: later)
        #expect(await dependencies.server?.refresh() == true)
        #expect(await dependencies.downloads.downloads().map(\.ref) == [MediaRef(.podcasts, FakeNeptoneServer.id(0xEA))])
    }

    @Test func storageIsCountedPerKindAndRemoveAllErasesEverything() async throws {
        let repository = MockDownloadsRepository()
        await repository.enqueue(DownloadRequest(ref: MediaRef(.music, "t1"), title: "T1", audioVersion: "a", expectedDigest: nil))
        await repository.enqueue(DownloadRequest(ref: MediaRef(.audiobooks, "b1"), title: "B1", audioVersion: "b", expectedDigest: nil))
        let model = DownloadsModel()
        await model.bind(repository)
        await model.reload()
        #expect(model.count(for: .music) == 1 && model.count(for: .audiobooks) == 1 && model.count(for: .podcasts) == 0)
        #expect(model.usedBytes(for: .music) + model.usedBytes(for: .audiobooks) == model.usedBytes)

        model.removeAll()
        for _ in 0..<50 where !(await repository.downloads().isEmpty) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await repository.downloads().isEmpty)
    }

    @Test func downloadedScenarioStartsWithDownloads() async throws {
        let dependencies = try #require(AppDependencies.fakeServer(FakeNeptoneServer(), network: ManualNetworkMonitor(.wifi), scenario: .downloaded))
        await dependencies.prepare?()
        let records = await dependencies.downloads.downloads()
        #expect(records.map(\.ref.kind).sorted { $0.rawValue < $1.rawValue } == [.audiobooks, .music, .music], "\(records)")
    }
}
