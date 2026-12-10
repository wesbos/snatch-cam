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
    /// Times the Mac's output device changed (headphones plugged in, AirPods connected) and the tap moved to it.
    public var outputDeviceChanges: Int?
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
    /// Counters of the correctors replaced at output-device changes. `queue` only.
    private var retiredDrift = DriftStats()
    public var drift: DriftStats? { queue.sync { corrector.map { $0.stats.continuing(retiredDrift) } } }
    public func takeLevels() -> AudioLevels? { lock.withLock { corrector }?.takeLevels() }
    public func takeMeter() -> [Double]? { lock.withLock { corrector }?.takeMeterPeaks() }
    private let queue = DispatchQueue(label: "system.audio", qos: .userInteractive)
    /// Creating, destroying and rebuilding the tap. Never the IO queue: stopping a device from the queue its IO
    /// block runs on can wait on itself.
    private let control = DispatchQueue(label: "system.audio.control", qos: .userInitiated)
    private var running = false
    /// The output device the aggregate is clocked by and whose latency is applied.
    private var boundDevice = AudioObjectID(kAudioObjectUnknown)
    private var boundUID: String?
    private var defaultListener: AudioObjectPropertyListenerBlock?
    private var aliveListener: AudioObjectPropertyListenerBlock?
    private let _failure = Locked<String?>(nil)
    /// Why system audio is no longer being captured (the output device changed to one the take cannot follow).
    public var failure: String? { _failure.value }
    private let _stats = Locked(SystemAudioStats())
    private let lock = NSLock()
    private var sink: ((CMSampleBuffer) -> Void)?
    public private(set) var channels = 2
    /// Host time of the next sample the timeline expects. Gaps before it are filled with generated silence.
    private var nextPTS: CMTime?
    private var silenceTimer: DispatchSourceTimer?
    private var outputLatency = CMTime.zero
    public var stats: SystemAudioStats { _stats.value }
    /// Where the timeline handed to the sink ends (nil until attached).
    public var timelineEnd: CMTime? { queue.sync { nextPTS } }

    public init() {}

    public func start() throws {
        try control.sync {
            try open(matching: nil)
            running = true
            // Follow the Mac's output: switching to AirPods mid-session would leave the tap clocked by, and delayed
            // for, a device nothing plays through any more.
            var addr = Self.defaultOutputAddress
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputChanged() }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, control, block) == noErr { defaultListener = block }
        }
    }

    static var defaultOutputAddress: AudioObjectPropertyAddress {
        // The main output. kAudioHardwarePropertyDefaultSystemOutputDevice is the alert / sound-effects device.
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    static var aliveAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// On the control queue: the default output changed, or the bound device went away.
    private func outputChanged() {
        guard running else { return }
        let now = try? Self.defaultOutput()
        var alive: UInt32 = 0, size = UInt32(4), addr = Self.aliveAddress
        let boundAlive = AudioObjectGetPropertyData(boundDevice, &addr, 0, nil, &size, &alive) == noErr && alive != 0
        if boundAlive, now?.uid == boundUID { return }
        // While a take is being written the files are fixed at one sample rate and channel count.
        let attached = lock.withLock { sink != nil }
        let required = attached ? (rate: outASBD.mSampleRate, channels: channels) : nil
        close()
        do {
            try open(matching: required)
            _stats.mutate { $0.outputDeviceChanges = ($0.outputDeviceChanges ?? 0) + 1 }
            _failure.mutate { $0 = nil }
        } catch {
            close()
            // The silence timer keeps the timeline going, so the files stay the right length.
            _failure.mutate { $0 = "the output device changed and system audio could not follow it (\(error)); silence is being recorded" }
        }
    }

    /// Creates the tap, its aggregate device and IO for the current default output. With `matching`, fails if the
    /// new device's format differs. On the control queue.
    private func open(matching: (rate: Double, channels: Int)?) throws {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObjects())
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        desc.name = "Snatch Cam system audio"
        var st = AudioHardwareCreateProcessTap(desc, &tapID)
        guard st == noErr else { throw SnatchError.permission("process tap \(st) (System Audio Recording permission?)") }

        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var newASBD = AudioStreamBasicDescription()
        st = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &newASBD)
        guard st == noErr else { throw SnatchError.capture("tap format \(st)") }
        let newChannels = Int(newASBD.mChannelsPerFrame)
        if let m = matching, m.rate != newASBD.mSampleRate || m.channels != newChannels {
            throw SnatchError.capture("it runs at \(Int(newASBD.mSampleRate)) Hz, \(newChannels) ch; the take is \(Int(m.rate)) Hz, \(m.channels) ch")
        }
        var newFormat: CMAudioFormatDescription?
        st = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &newASBD, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &newFormat)
        guard st == noErr else { throw SnatchError.capture("tap format desc \(st)") }
        let dc = try DriftCorrector(sampleRate: newASBD.mSampleRate, channels: newChannels)
        let output = try Self.defaultOutput()
        let outputUID = output.uid
        let latency = Self.outputLatency(of: output.device)
        // The IO block reads these on its queue; it is not running now (first start, or the old device was stopped).
        queue.sync {
            asbd = newASBD; format = newFormat; channels = newChannels
            if let old = lock.withLock({ corrector }) { retiredDrift = old.stats.continuing(retiredDrift) }
            lock.withLock { corrector = dc }
            outASBD = CMAudioFormatDescriptionGetStreamBasicDescription(dc.outputFormat)!.pointee
            outputLatency = latency
        }
        boundDevice = output.device; boundUID = outputUID
        _stats.mutate { $0.outputLatencyMs = latency.seconds * 1000 }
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

        var alive = Self.aliveAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputChanged() }
        if AudioObjectAddPropertyListenerBlock(boundDevice, &alive, control, block) == noErr { aliveListener = block }
    }

    /// Stops IO and destroys the tap and aggregate. On the control queue.
    private func close() {
        if let aliveListener {
            var alive = Self.aliveAddress
            AudioObjectRemovePropertyListenerBlock(boundDevice, &alive, control, aliveListener)
        }
        aliveListener = nil
        if let procID { AudioDeviceStop(aggregateID, procID); AudioDeviceDestroyIOProcID(aggregateID, procID) }
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil; aggregateID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Stops delivering to the sink but keeps the tap running (a take that failed to start: monitoring carries on).
    public func detach() {
        queue.sync { silenceTimer?.cancel(); silenceTimer = nil; nextPTS = nil }
        setSink(nil)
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

    private func setSink(_ s: ((CMSampleBuffer) -> Void)?) { lock.lock(); sink = s; lock.unlock() }

    private var sampleRate: CMTimeScale { CMTimeScale(outASBD.mSampleRate) }

    /// Emits zeroed buffers from nextPTS up to `end`, in chunks of at most 0.5 s.
    private func emitSilence(until end: CMTime, stopping: Bool = false) {
        lock.lock(); let sink = sink; lock.unlock()
        guard let sink, let format = corrector?.outputFormat, var next = nextPTS else { return }
        while next < end {
            let frames = min(Int(((end - next).seconds * outASBD.mSampleRate).rounded()), Int(outASBD.mSampleRate / 2))
            guard frames > 0, let sb = Self.silentBuffer(frames: frames, pts: next, asbd: outASBD, format: format) else { break }
            sink(sb)
            _stats.mutate { $0.silenceFramesGenerated += frames }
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
        guard let sb = corrector?.process(raw) else {
            if corrector?.unsupportedFormat == true { _failure.mutate { if $0 == nil { $0 = "the output device delivers audio in a format that cannot be read" } } }
            return
        }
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
                guard skip < frames else { _stats.mutate { $0.framesTrimmed += frames }; return }
                var trimmed: CMSampleBuffer?
                guard CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sb, sampleRange: CFRange(location: skip, length: frames - skip), sampleBufferOut: &trimmed) == noErr,
                      let trimmed else { return }
                _stats.mutate { $0.framesTrimmed += skip }
                sink(trimmed)
                nextPTS = next + CMTime(value: CMTimeValue(frames - skip), timescale: sampleRate)
                return
            }
        }
        sink(sb)
        _stats.mutate { $0.framesCaptured += frames }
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
        control.sync {
            running = false
            if let defaultListener {
                var addr = Self.defaultOutputAddress
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, control, defaultListener)
            }
            defaultListener = nil
            close()
        }
    }

    /// The Mac's main output device and its UID.
    static func defaultOutput() throws -> (device: AudioObjectID, uid: String) {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = defaultOutputAddress
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr, device != kAudioObjectUnknown else {
            throw SnatchError.capture("no default output")
        }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &uid) == noErr, let uid else { throw SnatchError.capture("output uid") }
        return (device, uid.takeRetainedValue() as String)
    }

    static func defaultOutputUID() throws -> String { try defaultOutput().uid }

    /// The default output's latency. See `outputLatency(of:)`.
    static func outputLatency() -> CMTime { (try? defaultOutput()).map { outputLatency(of: $0.device) } ?? .zero }

    /// An output device's latency: device + safety offset + stream latency + IO buffer, in seconds.
    static func outputLatency(of dev: AudioObjectID) -> CMTime {
        func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
            var v: UInt32 = 0; var size = UInt32(4)
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : 0
        }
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
