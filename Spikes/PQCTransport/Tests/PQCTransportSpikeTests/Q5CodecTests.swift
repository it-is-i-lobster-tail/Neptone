import AVFoundation
import AudioToolbox
import Foundation
import SpikeObjC
import XCTest
@testable import PQCTransportSpike

/// Which lossy/lossless container+codec combinations AVFoundation on iOS can
/// open, play, and seek accurately. Fixtures are a 30 s stepped tone whose
/// frequency is 300 + 50*floor(t) Hz, so the decoded frequency after a seek
/// tells us which second we landed in.
final class CodecTests: XCTestCase {
    static let files = ["aac_lc.m4a", "he_aac.m4a", "he_aac_v2.m4a", "mp3.mp3", "opus.ogg", "opus_mp4.mp4", "opus.caf", "flac.flac", "flac_mp4.mp4", "alac.m4a"]

    /// Zero-crossing frequency estimate of channel 0.
    static func frequency(_ samples: UnsafeBufferPointer<Float>, stride: Int, sampleRate: Double) -> Double {
        var crossings = 0
        var prev = samples[0]
        var i = stride
        while i < samples.count {
            let s = samples[i]
            if (prev < 0) != (s < 0) { crossings += 1 }
            prev = s
            i += stride
        }
        let frames = samples.count / stride
        return Double(crossings) / 2 / (Double(frames) / sampleRate)
    }
    static func second(forFrequency f: Double) -> Int { Int(((f - 300) / 50).rounded()) }

    func testCodecSupportMatrix() async throws {
        let mimes = AVURLAsset.audiovisualMIMETypes()
        Spike.log("CODEC AVURLAsset.audiovisualMIMETypes contains audio/ogg=\(mimes.contains("audio/ogg")) application/ogg=\(mimes.contains("application/ogg")) audio/opus=\(mimes.contains("audio/opus")) audio/flac=\(mimes.contains("audio/flac")) audio/mp4=\(mimes.contains("audio/mp4"))")
        var size: UInt32 = 0
        AudioFileGetGlobalInfoSize(kAudioFileGlobalInfo_ReadableTypes, 0, nil, &size)
        var types = [OSType](repeating: 0, count: Int(size) / 4)
        AudioFileGetGlobalInfo(kAudioFileGlobalInfo_ReadableTypes, 0, nil, &size, &types)
        let fourcc = types.map { t in String(bytes: [24, 16, 8, 0].map { UInt8((t >> $0) & 0xff) }, encoding: .ascii) ?? "?" }
        Spike.log("CODEC AudioFile readable types: \(fourcc.joined(separator: ","))")
        var dsize: UInt32 = 0
        AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &dsize)
        var decs = [OSType](repeating: 0, count: Int(dsize) / 4)
        AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &dsize, &decs)
        Spike.log("CODEC decoders: \(decs.map { t in String(bytes: [24, 16, 8, 0].map { UInt8((t >> $0) & 0xff) }, encoding: .ascii) ?? "?" }.joined(separator: ","))")

        for f in Self.files {
            let url = Spike.file("media/\(f)")
            guard FileManager.default.fileExists(atPath: url.path) else { Spike.log("CODEC \(f): fixture missing"); continue }
            var row: [String] = []
            // 1. AVURLAsset
            let asset = AVURLAsset(url: url)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let dur = (try? await asset.load(.duration))?.seconds ?? .nan
            let tracks = (try? await asset.loadTracks(withMediaType: .audio))?.count ?? 0
            row.append(String(format: "asset playable=%@ tracks=%d duration=%.3fs", playable ? "Y" : "N", tracks, dur))
            // 2. AVAudioFile random access
            do {
                let af = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
                let sr = af.processingFormat.sampleRate
                let lenErrMs = (Double(af.length) / sr - 30.0) * 1000
                var seconds: [Int] = []
                var seekErr: String?
                for target in [12.5, 25.5, 3.5] {
                    seekErr = SpikeCatchException { af.framePosition = AVAudioFramePosition(target * sr) }
                    if seekErr != nil { break }
                    let n = AVAudioFrameCount(sr * 0.1)
                    let buf = AVAudioPCMBuffer(pcmFormat: af.processingFormat, frameCapacity: n)!
                    try af.read(into: buf, frameCount: n)
                    let fq = Self.frequency(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)), stride: 1, sampleRate: sr)
                    seconds.append(Self.second(forFrequency: fq))
                }
                if let seekErr { row.append(String(format: "AVAudioFile opens (length-error=%+.1fms) but framePosition seek RAISES: %@", lenErrMs, seekErr)); throw CancellationError() }
                row.append(String(format: "AVAudioFile OK length-error=%+.1fms seek12.5/25.5/3.5->sec %@ %@", lenErrMs, seconds.map(String.init).joined(separator: "/"), seconds == [12, 25, 3] ? "ACCURATE" : "INACCURATE"))
            } catch is CancellationError {
            } catch {
                row.append("AVAudioFile FAILED \(Spike.describe(error))")
            }
            // 3. AVAssetReader starting at 12.5 s
            if tracks > 0, let track = try? await asset.loadTracks(withMediaType: .audio).first {
                do {
                    let reader = try AVAssetReader(asset: asset)
                    reader.timeRange = CMTimeRange(start: CMTime(seconds: 12.5, preferredTimescale: 48000), duration: CMTime(seconds: 0.2, preferredTimescale: 48000))
                    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2])
                    reader.add(out)
                    reader.startReading()
                    var samples: [Float] = []
                    while samples.count < 4800 * 2, let sb = out.copyNextSampleBuffer(), let bb = CMSampleBufferGetDataBuffer(sb) {
                        var len = 0; var ptr: UnsafeMutablePointer<CChar>?
                        CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
                        ptr!.withMemoryRebound(to: Float.self, capacity: len / 4) { samples.append(contentsOf: UnsafeBufferPointer(start: $0, count: len / 4)) }
                    }
                    if samples.count >= 9600 {
                        let fq = samples.withUnsafeBufferPointer { Self.frequency(UnsafeBufferPointer(rebasing: $0[0..<9600]), stride: 2, sampleRate: 48000) }
                        row.append("AVAssetReader@12.5s->sec \(Self.second(forFrequency: fq)) \(Self.second(forFrequency: fq) == 12 ? "ACCURATE" : "INACCURATE")")
                    } else {
                        row.append("AVAssetReader status=\(reader.status.rawValue) err=\(reader.error.map { Spike.describe($0) } ?? "-") samples=\(samples.count)")
                    }
                } catch { row.append("AVAssetReader FAILED \(Spike.describe(error))") }
            }
            // 4. AVPlayer (local file)
            let r = await AudioProbe.playAndSeek(url)
            row.append("AVPlayer(local) \(r.ok ? "PLAYS+SEEKS" : "FAIL") \(r.detail)")
            Spike.log("CODEC \(f): " + row.joined(separator: " | "))
        }
    }
}
