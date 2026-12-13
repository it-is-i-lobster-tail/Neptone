import AVFoundation
import MediaToolbox
import Foundation

/// Collects decoded PCM from an AVPlayerItem via MTAudioProcessingTap together
/// with the *source* timestamps AVFoundation attaches to each buffer, so we
/// can check that the audio heard after a seek is really the audio at the
/// reported time (fixtures encode the second in the tone frequency).
final class TapProbe: @unchecked Sendable {
    let lock = NSLock()
    var sampleRate: Double = 48000
    var interleavedChannels = 1
    var chunks: [(start: Double, samples: [Float])] = []

    func append(_ start: Double, _ s: [Float]) {
        lock.lock(); chunks.append((start, s)); lock.unlock()
    }

    /// Frequency-derived second of the audio whose source time is >= t,
    /// using ~120 ms of contiguous samples. Returns (sourceTime, contentSecond).
    func contentSecond(after t: Double) -> (Double, Int)? {
        lock.lock(); let cs = chunks; lock.unlock()
        guard let i = cs.firstIndex(where: { $0.start >= t && $0.start.isFinite }) else { return nil }
        var buf: [Float] = []
        var j = i
        let need = Int(sampleRate * 0.12)
        while j < cs.count, buf.count < need { buf += cs[j].samples; j += 1 }
        guard buf.count >= need / 2 else { return nil }
        let f = buf.withUnsafeBufferPointer { CodecTests.frequency($0, stride: 1, sampleRate: sampleRate) }
        return (cs[i].start, CodecTests.second(forFrequency: f))
    }

    /// Precise timeline check. The tap labels the first buffer rendered after
    /// a seek with exactly the seek time; later per-buffer timestamps jitter by
    /// ~10 ms, so content time is reconstructed by counting samples from that
    /// first post-seek buffer. Finds where the tone steps from second k-1 to k
    /// (content time exactly k.000) and returns (sample-derived time - k) in ms:
    /// positive = the decoder delivered audio later than the seek promised.
    func boundaryOffsetMs(seekTo: Double) -> (offsetMs: Double, step: Int)? {
        lock.lock(); let cs = chunks; lock.unlock()
        guard let i0 = cs.lastIndex(where: { abs($0.start - seekTo) < 0.001 }) else { return nil }
        let s = cs[i0...].flatMap { $0.samples }
        let w = Int(sampleRate * 0.08), step = max(1, Int(sampleRate * 0.001))
        guard s.count > w * 2 else { return nil }
        func freq(_ c: Int) -> Double {
            var crossings = 0
            for j in (c - w / 2 + 1)..<(c + w / 2) where (s[j - 1] < 0) != (s[j] < 0) { crossings += 1 }
            return Double(crossings) / 2 / (Double(w) / sampleRate)
        }
        // Content second at the start of the post-seek audio, then the next step.
        // Skip the short silent/ramped region AVPlayer renders right after a seek.
        guard let audible = s.firstIndex(where: { abs($0) > 0.05 }), audible + w + Int(sampleRate * 0.02) < s.count else { return nil }
        let first = CodecTests.second(forFrequency: freq(audible + w / 2 + Int(sampleRate * 0.02)))
        let k = first + 1
        let mid = 300 + 50 * Double(k) - 25
        var i = audible + w / 2 + Int(sampleRate * 0.02)
        while i + w / 2 < s.count {
            if freq(i) >= mid { return ((seekTo + Double(i) / sampleRate - Double(k)) * 1000, k) }
            i += step
        }
        return nil
    }

    func attach(to item: AVPlayerItem, track: AVAssetTrack) {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(self).toOpaque(),
            init: { _, clientInfo, storageOut in storageOut.pointee = clientInfo },
            finalize: { tap in Unmanaged<TapProbe>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, fmt in
                let p = Unmanaged<TapProbe>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                p.sampleRate = fmt.pointee.mSampleRate
                let nonInterleaved = fmt.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
                p.interleavedChannels = nonInterleaved ? 1 : Int(fmt.pointee.mChannelsPerFrame)
            },
            unprepare: nil,
            process: { tap, frames, _, abl, framesOut, flagsOut in
                var tr = CMTimeRange()
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, abl, flagsOut, &tr, framesOut) == noErr else { return }
                let p = Unmanaged<TapProbe>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let list = UnsafeMutableAudioBufferListPointer(abl)
                guard let data = list[0].mData else { return }
                let n = Int(framesOut.pointee)
                let stride = p.interleavedChannels
                let f = data.assumingMemoryBound(to: Float.self)
                var out = [Float](repeating: 0, count: n)
                for k in 0..<n { out[k] = f[k * stride] }
                p.append(tr.start.seconds, out)
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr, let tap else { return }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
    }
}

enum AudioProbe {
    struct Result { let ok: Bool; let accurate: Bool?; let detail: String }

    /// Plays `url`, seeks to `seekTo` with zero tolerance, and checks
    /// (1) timeControlStatus == .playing with advancing time before and after,
    /// (2) via the tap, that the decoded content after the seek is from the right second.
    @MainActor
    static func playAndSeek(_ url: URL, seekTo: Double = 20.5) async -> Result {
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let probe = TapProbe()
        if let track = try? await asset.loadTracks(withMediaType: .audio).first {
            probe.attach(to: item, track: track)
        }
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.play()
        let playing = await Spike.wait(10) { player.timeControlStatus == .playing && player.currentTime().seconds > 0.3 }
        guard playing else {
            let err = item.error.map { Spike.describe($0) } ?? "status=\(item.status.rawValue) tcs=\(player.timeControlStatus.rawValue) reason=\(player.reasonForWaitingToPlay?.rawValue ?? "-")"
            player.pause()
            return Result(ok: false, accurate: nil, detail: "never reached .playing: \(err)")
        }
        let t0 = player.currentTime().seconds
        let seekStart = Date()
        let finished = await player.seek(to: CMTime(seconds: seekTo, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        let seekMs = Date().timeIntervalSince(seekStart) * 1000
        let afterSeek = player.currentTime().seconds
        let advancing = await Spike.wait(10) { player.timeControlStatus == .playing && player.currentTime().seconds > seekTo + 1.8 }
        let end = player.currentTime().seconds
        let tcs = player.timeControlStatus
        player.pause()
        var acc = "tap: no data"
        var accurate: Bool?
        if ProcessInfo.processInfo.environment["SPIKE_TAP_DEBUG"] != nil {
            probe.lock.lock()
            let dbg = probe.chunks.filter { $0.start >= seekTo - 1.5 && $0.start < seekTo + 1.5 }.prefix(30).map { String(format: "%.4f/%d", $0.start, $0.samples.count) }
            probe.lock.unlock()
            let lead = probe.chunks.last(where: { abs($0.start - seekTo) < 0.001 }).map { c in c.samples.firstIndex(where: { abs($0) > 0.05 }) ?? -1 } ?? -2
            Spike.log("TAPDEBUG \(url.lastPathComponent) sr=\(probe.sampleRate) leadingSilentSamples=\(lead) chunks=\(dbg)")
        }
        if let (off, kk) = probe.boundaryOffsetMs(seekTo: seekTo) {
            accurate = abs(off) <= 60
            acc = String(format: "tap: tone step into second %d heard at seek-relative t=%d%+.0f ms -> %@", kk, kk, off, accurate! ? "ACCURATE(<=60ms)" : "OFF")
        } else if let (src, sec) = probe.contentSecond(after: seekTo + 0.05) {
            accurate = sec == Int(src.rounded(.down))
            acc = String(format: "tap: audio at source t=%.3f contains second %d -> %@ (step not found)", src, sec, accurate! ? "ACCURATE" : "INACCURATE")
        }
        let detail = String(format: "playing at t=%.2f; seek(%.1f, tol 0) finished=%@ in %.0f ms -> reported %.3f; playing & advancing=%@ (t=%.2f, tcs=%d); %@",
                            t0, seekTo, finished ? "yes" : "no", seekMs, afterSeek, advancing ? "yes" : "no", end, tcs.rawValue, acc)
        return Result(ok: finished && advancing, accurate: accurate, detail: detail)
    }
}
