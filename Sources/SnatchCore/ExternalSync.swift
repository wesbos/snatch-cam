import Accelerate
import AVFoundation
import Foundation
import Vision

/// Lines an external clip up with a take by its sound, and guesses what kind of shot it is.
public enum ExternalSync {
    // MARK: Audio

    /// Mono float samples at `rate` from any media file's first audio track (video files included), handed to `body`
    /// a buffer at a time, so a long clip never has to fit in memory. Throws if reading fails part way: a short read
    /// must not pass for the whole file.
    ///
    /// `copyNextSampleBuffer` blocks until CoreMedia has decoded the next buffer, so the reading is done on `readQueue`
    /// and never on a Swift concurrency thread: there are only as many of those as cores, and a few readers waiting
    /// there starved everything else (on a 3-core CI runner the whole test suite stopped). `body` runs on that queue
    /// while the caller is suspended, one buffer at a time.
    static func readMono(_ url: URL, rate: Double, start: Double = 0, duration: Double? = nil,
                         _ body: (UnsafeBufferPointer<Float>) throws -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw SnatchError.notFound("no audio in \(url.lastPathComponent)") }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(out)
        if start > 0 || duration != nil {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, start), preferredTimescale: 48_000),
                                           duration: duration.map { CMTime(seconds: $0, preferredTimescale: 48_000) } ?? .positiveInfinity)
        }
        guard reader.startReading() else { throw reader.error ?? SnatchError.writer("can't read \(url.lastPathComponent)") }
        let cancelled = Locked(false)
        try await withoutActuallyEscaping(body) { body in
            // Only touched on readQueue, while this function waits for it.
            nonisolated(unsafe) let (reader, out, body) = (reader, out, body)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    readQueue.async {
                        done.resume(with: Result {
                            defer { if reader.status == .reading { reader.cancelReading() } }
                            var chunk: [Float] = []
                            while let sb = out.copyNextSampleBuffer() {
                                if cancelled.value { throw CancellationError() }
                                guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
                                let n = CMBlockBufferGetDataLength(block) / 4
                                if chunk.count != n { chunk = [Float](repeating: 0, count: n) }
                                chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
                                try chunk.withUnsafeBufferPointer(body)
                            }
                            if cancelled.value { throw CancellationError() }
                            if reader.status == .failed { throw reader.error ?? SnatchError.writer("reading \(url.lastPathComponent) failed part way") }
                        })
                    }
                }
            } onCancel: { cancelled.mutate { $0 = true } }
        }
    }

    /// Where `readMono` blocks on CoreMedia: a thread per reader, outside the Swift concurrency pool.
    private static let readQueue = DispatchQueue(label: "snatch.audio-read", qos: .userInitiated, attributes: .concurrent)

    /// All of `readMono` in one array: for the short excerpts sync works on.
    static func monoSamples(_ url: URL, rate: Double, start: Double = 0, duration: Double? = nil) async throws -> [Float] {
        var samples: [Float] = []
        try await readMono(url, rate: rate, start: start, duration: duration) { samples.append(contentsOf: $0) }
        return samples
    }

    /// Loudness envelope: RMS per `hop` samples, then the positive change (onsets), normalised.
    static func onsets(_ x: [Float], hop: Int) -> [Float] {
        let frames = x.count / hop
        guard frames > 1 else { return [] }
        var env = [Float](repeating: 0, count: frames)
        x.withUnsafeBufferPointer { p in
            for i in 0..<frames { vDSP_rmsqv(p.baseAddress! + i * hop, 1, &env[i], vDSP_Length(hop)) }
        }
        var d = [Float](repeating: 0, count: frames)
        for i in 1..<frames { d[i] = max(0, log10(env[i] + 1e-5) - log10(env[i - 1] + 1e-5)) }
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(d, 1, &d, 1, &mean, &sd, vDSP_Length(frames))
        return d.map { $0.isFinite ? $0 : 0 }
    }

    /// Normalised cross-correlation of `b` against `a` for lags in `range` (b[i] ↔ a[i + lag]). Returns best lag, score
    /// and the best score at least `exclusion` away (how unambiguous the peak is).
    static func bestLag(_ a: [Float], _ b: [Float], range: ClosedRange<Int>, exclusion: Int) -> (lag: Int, score: Float, runnerUp: Float) {
        var scores: [(Int, Float)] = []
        for lag in range {
            let i0 = max(0, -lag), i1 = min(b.count, a.count - lag)
            guard i1 - i0 > 50 else { continue }
            var dot: Float = 0
            b.withUnsafeBufferPointer { pb in a.withUnsafeBufferPointer { pa in
                vDSP_dotpr(pb.baseAddress! + i0, 1, pa.baseAddress! + i0 + lag, 1, &dot, vDSP_Length(i1 - i0))
            } }
            scores.append((lag, dot / Float(i1 - i0)))
        }
        guard let best = scores.max(by: { $0.1 < $1.1 }) else { return (0, 0, 0) }
        let second = scores.filter { abs($0.0 - best.0) > exclusion }.map(\.1).max() ?? 0
        return (best.0, best.1, second)
    }

    public struct SyncResult: Sendable {
        /// Seconds from the take's t0 to the clip's first frame.
        public var offset: Double
        /// "audio" when the sound lined up clearly, else "clock".
        public var method: String
        /// Peak / runner-up correlation (≥ 1.5 is a clear match).
        public var confidence: Double
    }

    /// Finds where `clip` sits in the take by matching its sound to the take's mic, searching ±`window` seconds around
    /// the clocks' guess. Falls back to the clock offset when the match isn't clear.
    /// `window` must cover how wrong the clocks can be (ExternalMedia.clockTolerance when matching by clock).
    /// `clipFrom` (clip seconds) is where to look, by default where the take begins; `excerpt` how much to look at.
    public static func align(clip: URL, takeAudio: URL, clockOffset: Double, window: Double = 15,
                             clipFrom: Double? = nil, excerpt: Double = 180) async -> SyncResult {
        let fallback = SyncResult(offset: clockOffset, method: "clock", confidence: 0)
        let rate = 8_000.0, hop = 40                       // 200 envelope frames per second (5 ms)
        // Up to 3 minutes of the overlap is plenty to lock on.
        let overlapStart = clipFrom ?? max(0, -clockOffset)  // clip time where the take begins
        guard let c = try? await monoSamples(clip, rate: rate, start: overlapStart, duration: excerpt),
              let m = try? await monoSamples(takeAudio, rate: rate, start: max(0, clockOffset + overlapStart - window), duration: excerpt + 2 * window),
              c.count > Int(rate) * 3, m.count > Int(rate) * 3 else { return fallback }
        let ec = onsets(c, hop: hop), em = onsets(m, hop: hop)
        // lag (frames) of clip within the mic excerpt; the clock guess is at `window` seconds into the excerpt.
        let guess = Int((clockOffset + overlapStart - max(0, clockOffset + overlapStart - window)) * rate / Double(hop))
        let span = Int(window * rate / Double(hop))
        let coarse = bestLag(em, ec, range: (guess - span)...(guess + span), exclusion: 40)
        let conf = coarse.runnerUp > 0 ? Double(coarse.score / coarse.runnerUp) : 0
        if ProcessInfo.processInfo.environment["SNATCH_SYNC_DEBUG"] != nil {
            print("sync: clip \(c.count) mic \(m.count) samples; guess \(guess) lag \(coarse.lag) score \(coarse.score) runner-up \(coarse.runnerUp) conf \(conf)")
        }
        guard coarse.score > 0, conf >= 1.4 else { return SyncResult(offset: clockOffset, method: "clock", confidence: conf) }
        // Refine to the sample on 10 s of raw audio around the coarse lag: the stretch of the clip with the most
        // going on. (Its first seconds may be silence, where this pass would lock onto noise.)
        let coarseSamples = coarse.lag * hop
        let n = min(c.count, Int(rate) * 10), frames = n / hop
        // Clip frame k ↔ mic frame k + lag: stay where both have sound.
        let lo = max(0, -coarse.lag), hi = min(ec.count - frames, (m.count - n) / hop - coarse.lag)
        var lag = coarseSamples
        if lo <= hi, frames > 0 {
            var sum = ec[lo..<(lo + frames)].reduce(0, +), best = sum, k0 = lo
            for k in stride(from: lo + 1, through: hi, by: 1) {
                sum += ec[k + frames - 1] - ec[k - 1]
                if sum > best { best = sum; k0 = k }
            }
            let s0 = k0 * hop
            let fine = bestLag(m, Array(c[s0..<(s0 + n)]), range: (coarseSamples + s0 - hop)...(coarseSamples + s0 + hop), exclusion: 4)
            if fine.score > 0 { lag = fine.lag - s0 }   // else keep the coarse lag (good to 5 ms)
        }
        let micExcerptStart = max(0, clockOffset + overlapStart - window)
        // Clip sample 0 (at clip time overlapStart) ↔ mic excerpt sample `lag`.
        let offset = micExcerptStart + Double(lag) / rate - overlapStart
        return SyncResult(offset: offset, method: "audio", confidence: conf)
    }

    /// How fast the clip's clock runs against the take's (seconds gained per second; +68e-6 is +68 ppm), measured by
    /// lining up a short excerpt near each end of the overlap. One offset is exact only where it was measured: two
    /// free-running clocks part by a frame every few minutes at camera-typical rates. nil when the overlap is shorter
    /// than `minSpan` seconds or either end has no clear match.
    public static func drift(clip: URL, takeAudio: URL, offset: Double, clipDuration: Double, takeDuration: Double,
                             minSpan: Double = 300) async -> Double? {
        let excerpt = 30.0
        let first = max(0, -offset)                                    // clip time where the overlap begins
        let last = min(clipDuration, takeDuration - offset) - excerpt  // the overlap's last `excerpt` seconds
        guard last - first >= minSpan else { return nil }
        // ±2 s covers the worst clocks (500 ppm) over an hour.
        let a = await align(clip: clip, takeAudio: takeAudio, clockOffset: offset, window: 2, clipFrom: first, excerpt: excerpt)
        let b = await align(clip: clip, takeAudio: takeAudio, clockOffset: offset, window: 2, clipFrom: last, excerpt: excerpt)
        guard a.method == "audio", b.method == "audio" else { return nil }
        return (b.offset - a.offset) / (last - first)
    }

    // MARK: Shot type

    public enum ShotType: String, Codable, Sendable, CaseIterable {
        case talkingHead = "talking-head", angle, broll = "b-roll"
        public var title: String { self == .talkingHead ? "Talking head" : self == .angle ? "Second angle" : "B-roll" }
    }

    /// Looks for faces in a few frames (from the proxy when there is one): a large, centred face most of the time is
    /// a talking head; a face that's smaller, off-centre or only sometimes there is a second angle; no face is b-roll.
    public static func classify(_ clip: ExternalMedia.Clip, matchedTake: Bool) async -> ShotType {
        var url = URL(fileURLWithPath: clip.path)
        if let proxy = clip.proxy {
            let link = FileManager.default.temporaryDirectory.appendingPathComponent("snatch-cls-\(UUID().uuidString).mp4")
            if (try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: proxy))) != nil { url = link }
        }
        defer { if url.path.contains("snatch-cls-") { try? FileManager.default.removeItem(at: url) } }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.maximumSize = CGSize(width: 480, height: 480)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let d = clip.duration ?? 10
        let times = (0..<6).map { CMTime(seconds: d * (Double($0) + 0.5) / 6, preferredTimescale: 600) }
        var withFace = 0, bigCentred = 0, frames = 0
        for await r in gen.images(for: times) {
            guard let img = try? r.image else { continue }
            frames += 1
            let req = VNDetectFaceRectanglesRequest()
            try? VNImageRequestHandler(cgImage: img).perform([req])
            guard let face = req.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) else { continue }
            withFace += 1
            let b = face.boundingBox
            if b.width * b.height > 0.025 && abs(b.midX - 0.5) < 0.22 { bigCentred += 1 }
        }
        guard frames > 0 else { return matchedTake ? .angle : .broll }
        let faceShare = Double(withFace) / Double(frames), centredShare = Double(bigCentred) / Double(frames)
        if centredShare >= 0.6 { return .talkingHead }
        if faceShare >= 0.4 || matchedTake { return .angle }
        return .broll
    }
}
