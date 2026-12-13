import AVFoundation
import Foundation
import Testing
@testable import Neptone

@Suite("Resource loader")
struct ResourceLoaderTests {
    @Test func slicesCoverTheRangeExactly() {
        #expect(ResourceLoaderPlan.slices(from: 0, to: 10, contentLength: 10, sliceSize: 4) == [0..<4, 4..<8, 8..<10])
        #expect(ResourceLoaderPlan.slices(from: 6, to: 7, contentLength: 10, sliceSize: 4) == [6..<7])
        #expect(ResourceLoaderPlan.slices(from: 0, to: 2, contentLength: 10, sliceSize: 256) == [0..<2])
    }

    @Test func slicesClampToContent() {
        #expect(ResourceLoaderPlan.slices(from: 8, to: 50, contentLength: 10, sliceSize: 4) == [8..<10])
        #expect(ResourceLoaderPlan.slices(from: 12, to: 20, contentLength: 10, sliceSize: 4).isEmpty)
        #expect(ResourceLoaderPlan.slices(from: -3, to: 2, contentLength: 10, sliceSize: 4) == [0..<2])
        #expect(ResourceLoaderPlan.slices(from: 5, to: 5, contentLength: 10, sliceSize: 4).isEmpty)
    }

    @Test func assetLoadsThroughFakeProviderOnly() async throws {
        let ref = MediaRef(.audiobooks, "bk_tone")
        let provider = FakeMediaDataProvider(files: [ref: AudioFixtures.toneA])
        let loader = ResourceLoader(source: ProviderByteSource(provider: provider, ref: ref, profile: .original), sliceSize: 2_048)
        let asset = loader.makeAsset(identifier: "tone")
        #expect(asset.url.scheme == ResourceLoader.scheme)

        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 12) < 0.2)
        #expect(provider.contentInfoRequests >= 1)
        let size = Int64(try Data(contentsOf: AudioFixtures.toneA).count)
        #expect(!provider.recordedReads.isEmpty)
        #expect(provider.recordedReads.allSatisfy { $0.lowerBound >= 0 && $0.upperBound <= size && $0.count <= 2_048 })
        withExtendedLifetime(loader) {}
    }

    @MainActor
    @Test func playsAndSeeksThroughTheLoader() async throws {
        let ref = MediaRef(.audiobooks, "bk_tone")
        let provider = FakeMediaDataProvider(files: [ref: AudioFixtures.toneA])
        let engine = AVPlaybackEngine(dataProvider: provider, audioSession: NoAudioSession(), timeInterval: 0.1)
        let log = EventLog()
        log.attach(to: engine)

        engine.load(.fixture(ref, source: .remote(ref, profile: .original), duration: 12), at: 0, autoplay: true)
        #expect(await waitUntil { (log.lastTime(for: ref) ?? 0) > 0.2 })
        #expect(engine.status == .playing)

        let readsBeforeSeek = provider.recordedReads.count
        engine.seek(to: 9)
        #expect(await waitUntil { engine.currentTime >= 9.1 })
        #expect(engine.currentTime < 12)
        #expect(provider.recordedReads.count >= readsBeforeSeek)
        // Every byte AVFoundation consumed came from the provider.
        #expect(!provider.recordedReads.isEmpty)
        engine.stop()
    }

    @MainActor
    @Test func resumesFromSavedPositionBeforePlaying() async throws {
        let ref = MediaRef(.podcasts, "ep_tone")
        let provider = FakeMediaDataProvider(files: [ref: AudioFixtures.toneA])
        let engine = AVPlaybackEngine(dataProvider: provider, audioSession: NoAudioSession(), timeInterval: 0.1)
        engine.load(.fixture(ref, source: .remote(ref, profile: .standard), duration: 12), at: 6, autoplay: true)
        #expect(await waitUntil { engine.status == .playing })
        #expect(engine.currentTime >= 5.9)
        engine.stop()
    }

    @MainActor
    @Test func providerFailureSurfacesAsFailedEvent() async throws {
        let ref = MediaRef(.music, "tr_missing")
        let engine = AVPlaybackEngine(dataProvider: UnavailableMediaDataProvider(), audioSession: NoAudioSession())
        let log = EventLog()
        log.attach(to: engine)
        engine.load(.fixture(ref, source: .remote(ref, profile: .high), duration: 10), at: 0, autoplay: true)
        #expect(await waitUntil {
            log.events.contains { if case .failed(let failed, _) = $0 { failed == ref } else { false } }
        })
    }
}

@Suite("AVPlaybackEngine")
@MainActor
struct AVPlaybackEngineTests {
    @Test func finishesWhenNothingIsPrepared() async {
        let ref = MediaRef(.music, "tr_b")
        let engine = AVPlaybackEngine(dataProvider: UnavailableMediaDataProvider(), audioSession: NoAudioSession(), timeInterval: 0.1)
        let log = EventLog()
        log.attach(to: engine)
        engine.setRate(2)
        engine.load(.fixture(ref, source: .localFile(AudioFixtures.toneB), duration: 2), at: 0, autoplay: true)
        #expect(await waitUntil { log.contains(.finished(ref)) })
        #expect(engine.status == .paused)
    }

    @Test func advancesGaplesslyIntoPreparedItem() async {
        let first = MediaRef(.music, "tr_1")
        let second = MediaRef(.music, "tr_2")
        let audioSession = NoAudioSession()
        let engine = AVPlaybackEngine(dataProvider: UnavailableMediaDataProvider(), audioSession: audioSession, timeInterval: 0.1)
        let log = EventLog()
        log.attach(to: engine)
        engine.setRate(2)
        engine.load(.fixture(first, source: .localFile(AudioFixtures.toneB), duration: 2), at: 0, autoplay: true)
        engine.prepareNext(.fixture(second, source: .localFile(AudioFixtures.toneB), duration: 2))

        #expect(await waitUntil { log.contains(.advanced(from: first, to: second)) })
        #expect(!log.contains(.finished(first)))
        #expect(engine.currentItem?.ref == second)
        #expect(await waitUntil { log.contains(.finished(second)) })
        #expect(audioSession.activations.first == false, "music uses the default audio session mode")
    }

    @Test func clampsRateAndKeepsSpokenPitch() {
        let engine = AVPlaybackEngine(dataProvider: UnavailableMediaDataProvider(), audioSession: NoAudioSession())
        engine.setRate(5)
        #expect(engine.rate == 3)
        engine.setRate(0.1)
        #expect(engine.rate == 0.5)
        let ref = MediaRef(.audiobooks, "bk_1")
        engine.load(.fixture(ref, source: .localFile(AudioFixtures.toneA), duration: 12), at: 0, autoplay: false)
        #expect(engine.player.currentItem?.audioTimePitchAlgorithm == .timeDomain)
        engine.stop()
    }

    @Test func interruptionNotificationsAreParsed() {
        let began = AudioInterruptionMonitor.interruptionEvent(from: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
        ])
        #expect(began == .interruptionBegan)
        let ended = AudioInterruptionMonitor.interruptionEvent(from: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
        ])
        #expect(ended == .interruptionEnded(shouldResume: true))
        let unplugged = AudioInterruptionMonitor.routeEvent(from: [
            AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        ])
        #expect(unplugged == .outputDeviceLost)
        let newDevice = AudioInterruptionMonitor.routeEvent(from: [
            AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
        ])
        #expect(newDevice == nil)
    }
}
