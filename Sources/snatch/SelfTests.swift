import AudioToolbox
import CoreMedia
import Foundation
import SnatchCore

/// snatch tap-probe: counts system-audio tap IO callbacks per 250 ms.
func tapProbe() async throws {
    // Counts tap IO callbacks per 250 ms while nothing (or something) plays.
    let tap = SystemAudioTap()
    do { try tap.start() } catch { fail("\(error)") }
    var last = 0
    var line = ""
    for _ in 0..<16 {
        try await Task.sleep(for: .milliseconds(250))
        let c = tap.callbackCount
        line += "\(c - last) "
        last = c
    }
    tap.stop()
    print("callbacks per 250 ms:", line)
}

/// A fixed-seed generator, so the self-test's jitter (and so its result) is the same on every run.
struct SelfTestRNG: RandomNumberGenerator {
    var state: UInt64 = 0x5EED
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// snatch selftest-drift: runs DriftCorrector against a simulated drifting device. Exits 1 when the result is
/// far outside what the corrector achieves (fit within 10 ppm, settled timing within 100 µs, 50 µs per click).
/// The limits are loose on purpose: after the simulated dropout the fit wanders by tens of µs for a while.
func selftestDrift() throws {
    allow("selftest-drift", flags: ["--no-dropout", "--clicks"], options: ["--ppm", "--jitter-ms"])
    var rng = SelfTestRNG()
    var failures: [String] = []
    // Simulated device at −68 ppm with ±0.3 ms timestamp jitter and a 100 ms dropout at 30 s.
    // Signal is a 1 kHz tone in *host* time, so perfectly corrected output equals sin(2π·1000·k/48000).
    let ppm = option("--ppm").flatMap(Double.init) ?? -68
    let fd = 48_000 * (1 + ppm / 1_000_000)
    let withDropout = !flag("--no-dropout")
    let clicks = flag("--clicks")
    let jitterMax = (option("--jitter-ms").flatMap(Double.init) ?? 0.3) / 1000
    let dc = try DriftCorrector(sampleRate: 48_000, channels: 1)
    var fmtASBD = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
    var fmt: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &fmtASBD, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
    let t0 = 1000.0
    var out: [Float] = []
    var firstOut: Double?
    var n = 0
    let total = Int(fd * 60)
    while n < total {
        let frames = 512
        let tDev = Double(n) / fd
        let dropped = withDropout && tDev > 30 && tDev < 30.1
        if !dropped {
            var samples = clicks
                ? (0..<frames).map { (n + $0) % Int(fd) == 0 ? Float(0.9) : 0 }   // a click at every device second
                : (0..<frames).map { Float(0.5 * sin(2 * .pi * 1000 * Double(n + $0) / fd)) }
            let bytes = frames * 4
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            CMBlockBufferReplaceDataBytes(with: &samples, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes)
            let jitter = jitterMax > 0 ? Double.random(in: -jitterMax...jitterMax, using: &rng) : 0
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: CMTime(seconds: t0 + tDev + jitter, preferredTimescale: 1_000_000_000), decodeTimeStamp: .invalid)
            var size = 4
            var sb: CMSampleBuffer?
            CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
            if let o = dc.process(sb!) {
                if firstOut == nil { firstOut = o.presentationTimeStamp.seconds }
                var len = 0; var ptr: UnsafeMutablePointer<CChar>?
                CMBlockBufferGetDataPointer(o.dataBuffer!, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
                let b = UnsafeRawPointer(ptr!).assumingMemoryBound(to: UInt8.self)
                for i in 0..<(len / 3) {
                    let v = Int32(bitPattern: UInt32(b[i*3]) << 8 | UInt32(b[i*3+1]) << 16 | UInt32(b[i*3+2]) << 24) >> 8
                    out.append(Float(v) / 8_388_608)
                }
            }
        }
        n += frames
    }
    // Error vs the ideal host-locked tone, per 5 s window (skipping the dropout window).
    let start = firstOut! - t0
    if clicks {
        // Each click was produced at host time t0 + s (device second s ≈ host second s × (1+ppm)).
        var peaks: [Int] = []
        for k in 1..<out.count where out[k] > 0.3 && out[k] >= out[k - 1] && (k + 1 == out.count || out[k] >= out[k + 1]) { peaks.append(k) }
        for p in peaks.prefix(4) + peaks.suffix(2) {
            let host = start + Double(p) / 48_000
            let s = (host * fd).rounded() / fd
            print(String(format: "  click at output %.6f s; produced at %.6f s → %+.1f µs", host, s, (host - s) * 1_000_000))
        }
        // Every click once the fit has settled, away from the dropout.
        var worst = 0.0
        for p in peaks {
            let host = start + Double(p) / 48_000
            if host > 5, !(withDropout && host > 29.5 && host < 40) { worst = max(worst, abs(host - (host * fd).rounded() / fd)) }
        }
        print(String(format: "worst settled click error %.1f µs (limit 50)", worst * 1_000_000))
        if worst > 50e-6 || peaks.count < 50 { print("FAIL"); exit(1) }
        print("PASS"); exit(0)
    }
    if abs(dc.stats.devicePPM - ppm) > 10 { failures.append(String(format: "fitted %.2f ppm, device is %.1f", dc.stats.devicePPM, ppm)) }
    if withDropout, dc.stats.discontinuities != 1 { failures.append("\(dc.stats.discontinuities) discontinuities found, 1 simulated") }
    print(String(format: "device %.1f ppm → fitted %.2f ppm, output %d samples for %.4f s of host time (ideal %.0f)",
                 ppm, dc.stats.devicePPM, out.count, 60 - start, (60 - start) * 48_000))
    for w in stride(from: 0, to: 55, by: 5) {
        let a = w * 48_000, b = min(out.count, a + 5 * 48_000)
        guard b > a else { break }
        var err = 0.0, sig = 0.0, lag = 0.0
        for k in a..<b {
            let t = start + Double(k) / 48_000
            let ideal = 0.5 * sin(2 * .pi * 1000 * t)
            err += pow(Double(out[k]) - ideal, 2); sig += ideal * ideal
            lag += Double(out[k]) * 0.5 * cos(2 * .pi * 1000 * t)
        }
        let offsetUs = atan2(-lag, sig) / (2 * .pi * 1000) * 1_000_000
        print(String(format: "  %2d–%2d s: error %6.1f dB, timing offset %+6.1f µs", w, w + 5, 10 * log10(err / sig), offsetUs))
        // Settled windows only: not the first 10 s (the fit is still forming) nor the 10 s after the dropout.
        let settled = w >= 10 && !(withDropout && w >= 30 && w < 40)
        if settled, 10 * log10(err / sig) > -3 || abs(offsetUs) > 100 {
            failures.append(String(format: "%d–%d s: error %.1f dB (limit −3), offset %+.1f µs (limit ±100)", w, w + 5, 10 * log10(err / sig), offsetUs))
        }
    }
    print(String(format: "output ends at host +%.6f s; input ended at +%.6f s", start + Double(out.count) / 48_000, Double(total) / fd))
    print("stats:", dc.stats)
    if failures.isEmpty { print("PASS") } else { print("FAIL\n  " + failures.joined(separator: "\n  ")); exit(1) }
}
