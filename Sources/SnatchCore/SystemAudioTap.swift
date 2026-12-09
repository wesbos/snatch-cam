import AudioToolbox
import CoreAudio
import CoreMedia
import Foundation

/// Captures system audio with a Core Audio process tap (macOS 14.4+), wrapped in a private aggregate device
/// with drift compensation. Our own process is excluded so app sounds never leak into the recording.
public struct SystemAudioStats: Codable, Sendable {
    public var framesCaptured = 0
    /// Silence generated while nothing was playing (the tap delivers no buffers then). Expected, not loss.
    public var silenceFramesGenerated = 0
    public var framesTrimmed = 0
    /// Added to tap timestamps: the output device's latency. The tap sees audio when it is mixed, but people (and
    /// video players lining picture up with sound) hear it this much later. Measured 28.4 ms vs 28.0 reported.
    public var outputLatencyMs: Double = 0
}

public final class SystemAudioTap: @unchecked Sendable {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var format: CMAudioFormatDescription?
    private var asbd = AudioStreamBasicDescription()
    /// The tap runs on the output device's clock; this locks it to the host clock. Everything downstream of it
    /// (silence, trimming, the sink) uses its 24-bit output format.
    private var corrector: DriftCorrector?
    private var outASBD = AudioStreamBasicDescription()
    public var drift: DriftStats? { queue.sync { corrector?.stats } }
    public func takeLevels() -> AudioLevels? { corrector?.takeLevels() }
    public func takeMeter() -> [Double]? { corrector?.takeMeterPeaks() }
    private let queue = DispatchQueue(label: "system.audio", qos: .userInteractive)
    private let lock = NSLock()
    private var sink: ((CMSampleBuffer) -> Void)?
    public private(set) var channels = 2
    public private(set) var firstCallbackAt: CMTime?
    /// Host time of the next sample the timeline expects. Gaps before it are filled with generated silence.
    private var nextPTS: CMTime?
    private var silenceTimer: DispatchSourceTimer?
    private var outputLatency = CMTime.zero
    public private(set) var stats = SystemAudioStats()

    public init() {}

    public func start() throws {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObjects())
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        desc.name = "Snatch Cam system audio"
        var st = AudioHardwareCreateProcessTap(desc, &tapID)
        guard st == noErr else { throw SnatchError.permission("process tap \(st) (System Audio Recording permission?)") }

        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        st = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        guard st == noErr else { throw SnatchError.capture("tap format \(st)") }
        channels = Int(asbd.mChannelsPerFrame)
        st = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        guard st == noErr else { throw SnatchError.capture("tap format desc \(st)") }
        let dc = try DriftCorrector(sampleRate: asbd.mSampleRate, channels: channels)
        corrector = dc
        outASBD = CMAudioFormatDescriptionGetStreamBasicDescription(dc.outputFormat)!.pointee

        let outputUID = try Self.defaultOutputUID()
        outputLatency = Self.outputLatency()
        stats.outputLatencyMs = outputLatency.seconds * 1000
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Snatch Cam Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Auto-start runs the tap's IO only while something plays, which loses the first ~300 ms of the first
            // sound after silence. Off: IO runs continuously from start(), so every sound arrives whole and on time.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregateID)
        guard st == noErr else { throw SnatchError.capture("aggregate device \(st)") }

        st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, inTime, _, _ in
            self?.handle(input, inTime)
        }
        guard st == noErr else { throw SnatchError.capture("io proc \(st)") }
        st = AudioDeviceStart(aggregateID, procID)
        guard st == noErr else { throw SnatchError.capture("device start \(st)") }
    }

    /// Starts delivering a continuous timeline from `origin`. The tap only produces buffers while something is
    /// playing, so silent stretches (including the start) are filled with generated silence on the host clock.
    public func attach(_ s: @escaping (CMSampleBuffer) -> Void, origin: CMTime) {
        queue.sync {
            lock.lock(); sink = s; lock.unlock()
            nextPTS = origin
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(50))
            t.setEventHandler { [weak self] in
                guard let self, let next = self.nextPTS else { return }
                // Stay 150 ms behind real time so a real buffer that is merely late still wins its slot.
                let target = HostClock.now() - CMTime(value: 150, timescale: 1000)
                if target > next { self.emitSilence(until: target) }
            }
            t.resume()
            silenceTimer = t
        }
    }

    public func setSink(_ s: ((CMSampleBuffer) -> Void)?) { lock.lock(); sink = s; lock.unlock() }

    private var sampleRate: CMTimeScale { CMTimeScale(outASBD.mSampleRate) }

    /// Emits zeroed buffers from nextPTS up to `end`, in chunks of at most 0.5 s.
    private func emitSilence(until end: CMTime, stopping: Bool = false) {
        lock.lock(); let sink = sink; lock.unlock()
        guard let sink, let format = corrector?.outputFormat, var next = nextPTS else { return }
        while next < end {
            let frames = min(Int(((end - next).seconds * outASBD.mSampleRate).rounded()), Int(outASBD.mSampleRate / 2))
            guard frames > 0, let sb = Self.silentBuffer(frames: frames, pts: next, asbd: outASBD, format: format) else { break }
            sink(sb)
            stats.silenceFramesGenerated += frames
            next = next + CMTime(value: CMTimeValue(frames), timescale: sampleRate)
        }
        nextPTS = next
    }

    static func silentBuffer(frames: Int, pts: CMTime, asbd: AudioStreamBasicDescription, format: CMAudioFormatDescription) -> CMSampleBuffer? {
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bufferCount = nonInterleaved ? Int(asbd.mChannelsPerFrame) : 1
        let bytesPerBuffer = frames * Int(asbd.mBytesPerFrame)
        let list = AudioBufferList.allocate(maximumBuffers: bufferCount)
        defer {
            for b in list { b.mData?.deallocate() }
            free(list.unsafeMutablePointer)
        }
        for i in 0..<bufferCount {
            let mem = UnsafeMutableRawPointer.allocate(byteCount: bytesPerBuffer, alignment: 16)
            memset(mem, 0, bytesPerBuffer)
            list[i] = AudioBuffer(mNumberChannels: nonInterleaved ? 1 : asbd.mChannelsPerFrame, mDataByteSize: UInt32(bytesPerBuffer), mData: mem)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                   sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                   sampleSizeArray: nil, sampleBufferOut: &sb) == noErr, let sb,
              CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: list.unsafePointer) == noErr
        else { return nil }
        return sb
    }

    public private(set) var callbackCount = 0
    private func handle(_ input: UnsafePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        callbackCount += 1
        if firstCallbackAt == nil { firstCallbackAt = HostClock.now() }
        guard let format, time.pointee.mFlags.contains(.hostTimeValid) else { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, asbd.mBytesPerFrame > 0 else { return }
        let inFrames = Int(first.mDataByteSize / asbd.mBytesPerFrame)
        guard inFrames > 0 else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
                                        presentationTimeStamp: HostClock.fromHostTime(time.pointee.mHostTime) + outputLatency, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                   sampleCount: inFrames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                   sampleSizeArray: nil, sampleBufferOut: &sb) == noErr, let raw = sb else { return }
        guard CMSampleBufferSetDataBufferFromAudioBufferList(raw, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: input) == noErr else { return }
        // Corrected output: exact host-clock timestamps, 24-bit interleaved. Runs during pre-roll too, to warm the fit.
        guard let sb = corrector?.process(raw) else { return }
        lock.lock(); let sink = sink; lock.unlock()
        guard let sink else { return }
        let frames = CMSampleBufferGetNumSamples(sb)
        let pts = sb.presentationTimeStamp
        if DriftCorrector.debug, let next = nextPTS {
            FileHandle.standardError.write(Data(String(format: "tap pts-now=%.1fms pts-next=%.1fms frames=%d silence=%d\n", (pts - HostClock.now()).seconds * 1000, (pts - next).seconds * 1000, frames, stats.silenceFramesGenerated).utf8))
        }
        let tolerance = CMTime(value: 2, timescale: 1000)
        if let next = nextPTS {
            if pts > next + tolerance {
                emitSilence(until: pts)       // the tap was idle: fill the gap
            } else if pts + tolerance < next {
                // Overlaps generated silence (or precedes t0): keep only the part from `next` on.
                let skip = Int(((next - pts).seconds * outASBD.mSampleRate).rounded())
                guard skip < frames else { stats.framesTrimmed += frames; return }
                var trimmed: CMSampleBuffer?
                guard CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sb, sampleRange: CFRange(location: skip, length: frames - skip), sampleBufferOut: &trimmed) == noErr,
                      let trimmed else { return }
                stats.framesTrimmed += skip
                sink(trimmed)
                nextPTS = next + CMTime(value: CMTimeValue(frames - skip), timescale: sampleRate)
                return
            }
        }
        sink(sb)
        stats.framesCaptured += frames
        nextPTS = (nextPTS.map { max($0, pts) } ?? pts) + CMTime(value: CMTimeValue(frames), timescale: sampleRate)
    }

    /// Fills silence up to `end` so the system-audio timeline is as long as the take.
    public func finish(at end: CMTime) {
        queue.sync {
            silenceTimer?.cancel(); silenceTimer = nil
            emitSilence(until: end)
        }
    }

    public func stop() {
        queue.sync { silenceTimer?.cancel(); silenceTimer = nil }
        setSink(nil)
        if let procID { AudioDeviceStop(aggregateID, procID); AudioDeviceDestroyIOProcID(aggregateID, procID) }
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil; aggregateID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown)
    }

    static func defaultOutputUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr else { throw SnatchError.capture("no default output") }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &uid) == noErr, let uid else { throw SnatchError.capture("output uid") }
        return uid.takeRetainedValue() as String
    }

    /// Default output device latency: device + safety offset + stream latency + IO buffer, in seconds.
    static func outputLatency() -> CMTime {
        func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
            var v: UInt32 = 0; var size = UInt32(4)
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : 0
        }
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev) == noErr else { return .zero }
        let out = kAudioDevicePropertyScopeOutput
        var streams = [AudioObjectID](repeating: 0, count: 16)
        var ss = UInt32(streams.count * MemoryLayout<AudioObjectID>.size)
        var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: out, mElement: kAudioObjectPropertyElementMain)
        let streamLatency = AudioObjectGetPropertyData(dev, &sa, 0, nil, &ss, &streams) == noErr && ss > 0
            ? u32(streams[0], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) : 0
        var rate = Float64(0); var rs = UInt32(8)
        var ra = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &ra, 0, nil, &rs, &rate) == noErr, rate > 0 else { return .zero }
        let frames = u32(dev, kAudioDevicePropertyLatency, out) + u32(dev, kAudioDevicePropertySafetyOffset, out)
            + streamLatency + u32(dev, kAudioDevicePropertyBufferFrameSize, out)
        // Sanity bound: a broken driver value must not shift audio by seconds.
        return CMTime(seconds: min(0.25, Double(frames) / rate), preferredTimescale: 1_000_000_000)
    }

    /// Core Audio process objects for this process, so the tap excludes us.
    static func ownProcessObjects() -> [AudioObjectID] {
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return st == noErr && obj != kAudioObjectUnknown ? [obj] : []
    }
}
