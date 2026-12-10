import Accelerate
import AudioToolbox
import CoreMedia
import Foundation

/// Peak level per channel since the last read, and how many samples hit full scale.
public struct AudioLevels: Codable, Sendable {
    public var peakDBFS: [Double]
    public var clippedSamples: Int
}

public struct DriftStats: Codable, Sendable {
    /// The device's sample clock against the host clock, as fitted over the take. −68 means it runs 68 ppm slow.
    public var devicePPM: Double = 0
    /// Net samples the resampler added (+) or removed (−) to stay locked to the host clock.
    public var correctionFrames: Double = 0
    /// Largest difference between a buffer's timestamp and the fitted clock, after the fit settled.
    public var maxJitterMs: Double = 0
    /// Times the input jumped (lost or repeated audio) by more than 3 ms; silence was inserted or audio dropped.
    public var discontinuities = 0
    public var insertedFrames = 0
    public var droppedFrames = 0
    /// Frames of long gaps skipped over (output timestamps jump; writers fill them with silence).
    public var skippedFrames = 0

    /// These stats with the counters of `earlier` added: a stream that had to start a new corrector part way
    /// (system audio after the output device changed) keeps counting from where the old one stopped, so the take's
    /// report, which subtracts the counters at frame zero, never goes negative. The clock fit is the newest one.
    public func continuing(_ earlier: DriftStats) -> DriftStats {
        var s = self
        s.correctionFrames += earlier.correctionFrames
        s.maxJitterMs = max(maxJitterMs, earlier.maxJitterMs)
        s.discontinuities += earlier.discontinuities
        s.insertedFrames += earlier.insertedFrames
        s.droppedFrames += earlier.droppedFrames
        s.skippedFrames += earlier.skippedFrames
        return s
    }
}

/// Resamples an audio stream onto the host clock, so sample k of the output is exactly at outStart + k/48000.
/// Audio devices run on their own crystal (a Volt 1 measured −68 ppm, ≈245 ms per hour); video is on the host
/// clock, so without this the audio slowly slides out of sync.
///
/// It fits the device clock from buffer timestamps (least squares with ~30 s memory), then a windowed-sinc
/// resampler reads the input at that rate. A slow control loop pulls the read position onto the fit, so the
/// ratio changes smoothly and never clicks.
public final class DriftCorrector {
    public let sampleRate: Double
    public let channels: Int
    public private(set) var stats = DriftStats()
    /// The input is in a format this cannot read (big-endian, an odd sample size). Nothing comes out; the owner
    /// reports it instead of recording silence.
    public private(set) var unsupportedFormat = false
    private let levels: Locked<(peaks: [Float], clipped: Int)>
    /// A second accumulator for fast UI meters, so reading meters never steals peaks from the health report.
    private let meter: Locked<[Float]>

    /// Peak per channel (dBFS) since the last call, for meters. Safe from any thread.
    public func takeMeterPeaks() -> [Double] {
        meter.mutate { v in
            let r = v.map { $0 > 0 ? 20 * log10(Double($0)) : -120 }
            v = Array(repeating: 0, count: v.count)
            return r
        }
    }

    /// Returns the peaks since the last call and resets them. Safe from any thread.
    public func takeLevels() -> AudioLevels {
        let l = levels.mutate { v -> (peaks: [Float], clipped: Int) in
            let r = v; v = (Array(repeating: 0, count: v.peaks.count), 0); return r
        }
        return AudioLevels(peakDBFS: l.peaks.map { $0 > 0 ? 20 * log10(Double($0)) : -120 }, clippedSamples: l.clipped)
    }
    public let outputFormat: CMAudioFormatDescription
    private var outASBD: AudioStreamBasicDescription

    // Input ring, interleaved Float32. ring[0] is absolute input sample `ringBase`.
    private var ring: [Float] = []
    private var ringBase: Int64 = 0
    private var inputEnd: Int64 = 0  // absolute index after the last input sample

    // Fit of residual r = host − n/sr against n, with exponential forgetting (centered sums for precision).
    private var hostRef: Double?
    private var w = 0.0, mn = 0.0, mr = 0.0, snn = 0.0, snr = 0.0
    private var slope = 0.0       // seconds of residual per input sample
    private var intercept = 0.0   // residual at n = 0
    private var fitSeconds = 0.0

    // Output timeline.
    private var outStart: CMTime?
    private var outCount: Int64 = 0
    private var readPos = 0.0     // absolute fractional input position of the next output sample

    // Windowed-sinc table: `phases`+1 rows of `taps` coefficients.
    /// A buffer this far from the fitted clock is a hole (lost buffer) or overlap, not jitter. Measured jitter is
    /// 0.005–0.016 ms on real devices, while a lost buffer is ≥ 5 ms, so anything over 3 ms is filled or trimmed.
    static let holeSeconds = 0.003
    /// Gaps up to this long are filled with zeros in place; longer ones jump the timeline.
    static let maxInsertSeconds = 0.25
    static let debug = ProcessInfo.processInfo.environment["SNATCH_DRIFT_DEBUG"] != nil
    private var debugCount = 0
    static let taps = 32
    static let phases = 512
    static let table: [Float] = makeTable()

    public init(sampleRate: Double = 48_000, channels: Int) throws {
        self.sampleRate = sampleRate
        self.channels = channels
        levels = Locked((Array(repeating: 0, count: channels), 0))
        meter = Locked(Array(repeating: 0, count: channels))
        outASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(3 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(3 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 24, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        var fmt: CMAudioFormatDescription?
        let st = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &outASBD, layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                                                magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
        guard st == noErr, let fmt else { throw SnatchError.capture("drift corrector format \(st)") }
        outputFormat = fmt
    }

    /// Feeds one input buffer (host-clock PTS) and returns the output that is now complete, as 24-bit interleaved PCM.
    public func process(_ sb: CMSampleBuffer) -> CMSampleBuffer? {
        guard let samples = Self.floatInterleaved(sb, channels: channels) else { unsupportedFormat = true; return nil }
        let frames = samples.count / channels
        guard frames > 0 else { return nil }
        let host = sb.presentationTimeStamp.seconds

        if hostRef == nil {
            hostRef = host
            outStart = sb.presentationTimeStamp
            ringBase = 0; inputEnd = 0; readPos = 0
        }
        let h = host - hostRef!

        // Where the fit says this buffer should start; a big miss means the device lost or repeated audio.
        let predicted = Double(inputEnd) / sampleRate + intercept + slope * Double(inputEnd)
        let miss = h - predicted
        if Self.debug, let pk = samples.indices.first(where: { abs(samples[$0]) > 0.2 }) {
            FileHandle.standardError.write(Data(String(format: "loud IN  at host %.4f (buffer h=%.4f +%d)\n", host + Double(pk / channels) / sampleRate, h, pk / channels).utf8))
        }
        if Self.debug, debugCount < 30 || debugCount % 200 == 0 {
            FileHandle.standardError.write(Data(String(format: "drift h=%.4f in=%lld frames=%d miss=%.2fms readPos=%.0f target=%.0f out=%lld wall=%.4f\n",
                h, inputEnd, frames, miss * 1000, readPos, targetPos(outCount), outCount, HostClock.now().seconds - hostRef!).utf8))
        }
        debugCount += 1
        var input = samples[...]
        if inputEnd > 0, abs(miss) > Self.holeSeconds {
            stats.discontinuities += 1
            let n = Int((abs(miss) * sampleRate).rounded())
            if miss > Self.maxInsertSeconds {
                // Long gap (e.g. a process tap that was idle): jump both timelines instead of buffering zeros.
                // The output PTS jumps too; writers fill the hole with silence.
                let ratio = 1 / (1 + slope * sampleRate)
                inputEnd += Int64(n)
                ring.removeAll(keepingCapacity: true)
                ringBase = inputEnd
                readPos += Double(n)
                outCount += Int64((Double(n) / ratio).rounded())
                stats.skippedFrames += n
            } else if miss > 0 {
                ring.append(contentsOf: repeatElement(0, count: n * channels))
                inputEnd += Int64(n)
                stats.insertedFrames += n
            } else {
                let drop = min(n, frames)
                input = input.dropFirst(drop * channels)
                stats.droppedFrames += drop
                if drop == frames { return nil }
            }
        } else {
            fit(n: Double(inputEnd), r: h - Double(inputEnd) / sampleRate, frames: frames)
            if fitSeconds > 5 { stats.maxJitterMs = max(stats.maxJitterMs, abs(miss) * 1000) }
        }
        ring.append(contentsOf: input)
        inputEnd += Int64(input.count / channels)
        return render()
    }

    private func fit(n: Double, r: Double, frames: Int) {
        let dt = Double(frames) / sampleRate
        let decay = exp(-dt / 30)
        w *= decay; snn *= decay; snr *= decay
        // Weighted Welford update.
        w += 1
        let dn = n - mn, dr = r - mr
        mn += dn / w
        mr += dr / w
        snn += dn * (n - mn)
        snr += dn * (r - mr)
        fitSeconds += dt
        if fitSeconds > 2, snn > 0 {
            // Clamp to ±1000 ppm: anything beyond that is a broken timestamp, not a crystal.
            slope = max(-1e-3 / sampleRate, min(1e-3 / sampleRate, snr / snn))
        }
        intercept = mr - slope * mn
        stats.devicePPM = -slope * sampleRate * 1_000_000
    }

    /// Input position (absolute, fractional) that belongs at output sample k according to the fit.
    private func targetPos(_ k: Int64) -> Double {
        // host(n) = n/sr + intercept + slope*n  →  n = (t − intercept) / (1/sr + slope)
        let t = Double(k) / sampleRate
        return (t - intercept) / (1 / sampleRate + slope)
    }

    private func render() -> CMSampleBuffer? {
        let half = Self.taps / 2
        // Ratio of input samples per output sample from the fit, plus a 1 s pull toward the fitted position.
        let base = 1 / (1 + slope * sampleRate)
        let err = targetPos(outCount) - readPos
        let ratio = base + max(-0.002, min(0.002, err / sampleRate))
        let available = Double(inputEnd - Int64(half) - 1) - readPos
        let n = max(0, Int(available / ratio))
        guard n > 0 else { return nil }

        var out = [Float](repeating: 0, count: n * channels)
        Self.table.withUnsafeBufferPointer { tab in
            ring.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    var pos = readPos
                    var a = [Float](repeating: 0, count: Self.taps)
                    for i in 0..<n {
                        let ip = Int64(pos.rounded(.down))
                        let frac = pos - Double(ip)
                        let ph = frac * Double(Self.phases)
                        let p0 = Int(ph)
                        let mix = Float(ph - Double(p0))
                        // Interpolate between two adjacent phase rows.
                        var m = mix
                        vDSP_vintb(tab.baseAddress! + p0 * Self.taps, 1, tab.baseAddress! + (p0 + 1) * Self.taps, 1, &m, &a, 1, vDSP_Length(Self.taps))
                        let first = Int(ip - ringBase) - (half - 1)
                        for c in 0..<channels {
                            var acc: Float = 0
                            if first >= 0 {
                                vDSP_dotpr(src.baseAddress! + first * channels + c, vDSP_Stride(channels), a, 1, &acc, vDSP_Length(Self.taps))
                            } else {
                                // Very start: treat samples before the first as silence.
                                for t in 0..<Self.taps where first + t >= 0 { acc += src[(first + t) * channels + c] * a[t] }
                            }
                            dst[i * channels + c] = acc
                        }
                        pos += ratio
                    }
                }
            }
        }
        var peaks = [Float](repeating: 0, count: channels)
        var clipped = 0
        for i in 0..<n {
            for c in 0..<channels {
                let a = abs(out[i * channels + c])
                if a > peaks[c] { peaks[c] = a }
                if a >= 0.999 { clipped += 1 }
            }
        }
        levels.mutate { v in
            for c in 0..<channels { v.peaks[c] = max(v.peaks[c], peaks[c]) }
            v.clipped += clipped
        }
        meter.mutate { v in for c in 0..<channels { v[c] = max(v[c], peaks[c]) } }
        let start = outStart! + CMTime(value: outCount, timescale: CMTimeScale(sampleRate))
        stats.correctionFrames += Double(n) * (1 - ratio)
        readPos += Double(n) * ratio
        outCount += Int64(n)

        // Keep only what future output can still touch.
        let keepFrom = max(ringBase, Int64(readPos.rounded(.down)) - Int64(half))
        let dropFrames = Int(keepFrom - ringBase)
        if dropFrames > 48_000 {
            ring.removeFirst(dropFrames * channels)
            ringBase = keepFrom
        }
        if Self.debug, let pk = out.indices.first(where: { abs(out[$0]) > 0.2 }) {
            FileHandle.standardError.write(Data(String(format: "loud OUT at host %.4f\n", (start + CMTime(value: CMTimeValue(pk / channels), timescale: CMTimeScale(sampleRate))).seconds).utf8))
        }
        return makeBuffer(out, frames: n, pts: start)
    }

    private func makeBuffer(_ samples: [Float], frames: Int, pts: CMTime) -> CMSampleBuffer? {
        let bytes = frames * channels * 3
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        var ptr: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &ptr)
        guard let raw = ptr.map({ UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self) }) else { return nil }
        for (i, s) in samples.enumerated() {
            let v = Int32(max(-8_388_608, min(8_388_607, (Double(s) * 8_388_608).rounded())))
            raw[i * 3] = UInt8(truncatingIfNeeded: v)
            raw[i * 3 + 1] = UInt8(truncatingIfNeeded: v >> 8)
            raw[i * 3 + 2] = UInt8(truncatingIfNeeded: v >> 16)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var size = Int(outASBD.mBytesPerFrame)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: outputFormat,
                                   sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                   sampleSizeArray: &size, sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }

    // MARK: - Format conversion

    /// Any LPCM layout (Int16, packed Int24, Int32, Float32; interleaved or not) → interleaved Float32.
    static func floatInterleaved(_ sb: CMSampleBuffer, channels outCh: Int) -> [Float]? {
        guard let fmt = sb.formatDescription, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        let frames = CMSampleBufferGetNumSamples(sb)
        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
                                                                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let rawList = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
        defer { rawList.deallocate() }
        let abl = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retained: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: listSize,
                                                                      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &retained) == noErr
        else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        let inCh = Int(asbd.mChannelsPerFrame)
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let alignedHigh = asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh != 0
        let bytesPerSample = nonInterleaved ? Int(asbd.mBytesPerFrame) : Int(asbd.mBytesPerFrame) / max(1, inCh)
        let bits = Int(asbd.mBitsPerChannel)
        // Refuse what read() cannot decode, rather than turning it into silence.
        let known: Set<Int> = isFloat ? [4, 8] : [2, 3, 4]
        guard asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0, known.contains(bytesPerSample), inCh > 0 else { return nil }

        func read(_ p: UnsafeRawPointer) -> Float {
            switch (isFloat, bytesPerSample) {
            case (true, 4): return p.loadUnaligned(as: Float.self)
            case (true, 8): return Float(p.loadUnaligned(as: Double.self))
            case (false, 2): return Float(p.loadUnaligned(as: Int16.self)) / 32_768
            case (false, 3):
                let b = p.assumingMemoryBound(to: UInt8.self)
                let v = Int32(bitPattern: UInt32(b[0]) << 8 | UInt32(b[1]) << 16 | UInt32(b[2]) << 24) >> 8
                return Float(v) / 8_388_608
            case (false, 4):
                let v = p.loadUnaligned(as: Int32.self)
                // 24-in-32 aligned low needs shifting up; aligned high (or true 32-bit) is already full-scale.
                let full = (bits == 24 && !alignedHigh) ? v << 8 : v
                return Float(full) / 2_147_483_648
            default: return 0
            }
        }

        var out = [Float](repeating: 0, count: frames * outCh)
        for c in 0..<outCh {
            let srcCh = min(c, inCh - 1)
            for f in 0..<frames {
                let p: UnsafeRawPointer?
                if nonInterleaved {
                    p = buffers[srcCh].mData.map { UnsafeRawPointer($0) + f * bytesPerSample }
                } else {
                    p = buffers[0].mData.map { UnsafeRawPointer($0) + (f * inCh + srcCh) * bytesPerSample }
                }
                if let p { out[f * outCh + c] = read(p) }
            }
        }
        return out
    }

    /// Kaiser-windowed sinc, cutoff 0.97 × Nyquist. Row p is the kernel for fractional offset p/phases;
    /// tap t multiplies input sample (floor(pos) − taps/2 + 1 + t). Each row is normalised to unity DC gain.
    static func makeTable() -> [Float] {
        let cutoff = 0.97, beta = 8.0
        func bessel0(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0
            for k in 1..<30 { term *= (x / 2 / Double(k)) * (x / 2 / Double(k)); sum += term }
            return sum
        }
        let half = Double(taps / 2)
        var t = [Float](repeating: 0, count: (phases + 1) * taps)
        for p in 0...phases {
            let frac = Double(p) / Double(phases)
            var row = [Double](repeating: 0, count: taps)
            for k in 0..<taps {
                let x = Double(k) - (half - 1) - frac   // distance from the wanted position
                let s = x == 0 ? cutoff : sin(.pi * cutoff * x) / (.pi * x)
                let r = x / half
                let win = abs(r) >= 1 ? 0 : bessel0(beta * (1 - r * r).squareRoot()) / bessel0(beta)
                row[k] = s * win
            }
            let sum = row.reduce(0, +)
            for k in 0..<taps { t[p * taps + k] = Float(row[k] / sum) }
        }
        return t
    }
}
