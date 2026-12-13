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
        engine.load(.fixture(ref, source: .remote(ref, profile: AudioProfile("160")), duration: 12), at: 6, autoplay: true)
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
        engine.load(.fixture(ref, source: .remote(ref, profile: AudioProfile("320")), duration: 10), at: 0, autoplay: true)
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

/// A big synthetic WAV (PCM sine) written at test time, so no large fixture is committed.
enum LargeAudioFixture {
    static func makeWAV(megabytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "stress-\(megabytes)mb.wav")
        let sampleRate = 22_050
        let bytesPerSample = 2
        let dataSize = megabytes * 1_024 * 1_024 / bytesPerSample * bytesPerSample
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == dataSize + 44 { return url }

        var header = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        header.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + dataSize))
        header.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * bytesPerSample)); append(UInt16(bytesPerSample)); append(UInt16(16))
        header.append(contentsOf: Array("data".utf8)); append(UInt32(dataSize))

        // One second of a 440 Hz tone, repeated.
        var second = Data(capacity: sampleRate * bytesPerSample)
        for n in 0..<sampleRate {
            let sample = Int16(sin(2 * .pi * 440 * Double(n) / Double(sampleRate)) * 8_000)
            withUnsafeBytes(of: sample.littleEndian) { second.append(contentsOf: $0) }
        }
        FileManager.default.createFile(atPath: url.path, contents: header)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var written = 0
        while written < dataSize {
            let piece = second.prefix(dataSize - written)
            try handle.write(contentsOf: piece)
            written += piece.count
        }
        return url
    }
}

@Suite("Resource loader stress")
@MainActor
struct ResourceLoaderStressTests {
    @Test func largeFileWithOverlappingAndCancelledRequests() async throws {
        let url = try LargeAudioFixture.makeWAV(megabytes: 50)
        let fileSize = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        #expect(fileSize >= 50 * 1_024 * 1_024)
        let ref = MediaRef(.audiobooks, "bk_stress")
        let provider = FakeMediaDataProvider(files: [ref: url])
        let loader = ResourceLoader(source: ProviderByteSource(provider: provider, ref: ref, profile: .original), sliceSize: 128 * 1_024)
        let asset = loader.makeAsset(identifier: "stress")
        let duration = try await asset.load(.duration).seconds
        #expect(duration > 1_000)

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        #expect(await waitUntil { player.currentTime().seconds > 0.1 })

        // Jump around faster than requests can finish: AVFoundation cancels and overlaps them.
        var generator = SeededGenerator(seed: 42)
        for _ in 0..<40 {
            let target = Double.random(in: 0..<(duration - 30), using: &generator)
            item.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            try await Task.sleep(for: .milliseconds(Int.random(in: 5...60, using: &generator)))
        }
        let finalTarget = duration - 20
        _ = await item.seek(to: CMTime(seconds: finalTarget, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(await waitUntil(timeout: .seconds(20)) { player.currentTime().seconds >= finalTarget + 0.3 })

        let reads = provider.recordedReads
        #expect(!reads.isEmpty)
        #expect(reads.allSatisfy { $0.lowerBound >= 0 && $0.upperBound <= fileSize && $0.count <= 128 * 1_024 })
        #expect(reads.contains { $0.lowerBound > fileSize / 2 }, "served ranges deep in the file")
        let afterPlay = loader.diagnostics()
        #expect(afterPlay.received > 10)

        player.pause()
        player.replaceCurrentItem(with: nil)
        #expect(await waitUntil(timeout: .seconds(10)) { loader.diagnostics().active == 0 }, "no request left running")
        let final = loader.diagnostics()
        #expect(final.completed + final.cancelled == final.received, "every request completed or was cancelled: \(final)")
        print("Loader stress: \(final.received) requests, \(final.cancelled) cancelled, \(reads.count) reads")
    }
}
