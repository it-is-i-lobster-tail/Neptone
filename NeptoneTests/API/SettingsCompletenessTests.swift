import Foundation
import Testing
@testable import Neptone

/// Settings against the plan: per-kind streaming quality and the cellular rule, per-show
/// auto-download, storage per kind with Remove All, and sign-out erasing everything.
@Suite("Settings")
@MainActor
struct SettingsCompletenessTests {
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
        try await repository.enqueue(DownloadRequest(ref: MediaRef(.music, "t1"), title: "T1", audioVersion: "a", expectedDigest: nil))
        try await repository.enqueue(DownloadRequest(ref: MediaRef(.audiobooks, "b1"), title: "B1", audioVersion: "b", expectedDigest: nil))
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
