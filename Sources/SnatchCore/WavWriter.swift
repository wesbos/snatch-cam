import AVFoundation
import CoreMedia
import Foundation

/// Crash-safe Broadcast WAV writer.
/// - Header sizes are patched every second, so a killed process leaves a valid file.
/// - The first sample is aligned to the take origin (silence-padded or trimmed), so every WAV starts exactly at t0.
/// - A `bext` chunk carries the time-of-day reference, so Resolve can sync by timecode.
/// - Past 4 GiB (24-bit stereo: about 4 h 08 min) the header becomes RF64, using a chunk reserved at the start.
/// - A write that fails (disk full, folder gone) stops the file and is kept in `failure`; it never crashes.
public final class WavWriter: @unchecked Sendable {
    /// What a finished file ended up as. Read after `finish`, so nothing still queued is missed.
    public struct Summary: Sendable {
        public var clock = AudioClockStats()
        public var sampleRate = 48_000.0
        /// False when no audio at or after t0 ever arrived: there is no file.
        public var wroteFile = false
        /// Silence before the first sample.
        public var paddedFrames = 0
        public var trimmedFrames = 0
        /// Silence written into holes after the start (e.g. idle system audio). Normal for taps, not for mics.
        public var gapFrames = 0
        /// Silence added at stop because the source ended before the take did.
        public var tailPaddedFrames = 0
        public var failure: String?
    }

    public let url: URL
    let origin: TakeOrigin
    /// Seconds since midnight written as the bext TimeReference: the take's timecode frame, so the WAV and the
    /// movies' timecode tracks name the same instant.
    let timeReferenceSeconds: Double
    let queue: DispatchQueue
    private var handle: FileHandle?
    private var asbd = AudioStreamBasicDescription()
    private var outBytesPerSample = 0
    private var channels = 0
    private var dataSizeOffset: UInt64 = 0
    private var dataBytes: UInt64 = 0
    private var lastPatch = Date.distantPast
    private var lastSync = Date()
    private var finished = false
    private var summary = Summary()
    private let _failure = Locked<String?>(nil)
    /// Why the file stopped being written, once it has. Safe from any thread.
    public var failure: String? { _failure.value }

    public init(url: URL, origin: TakeOrigin, timeReferenceSeconds: Double? = nil) {
        self.url = url
        self.origin = origin
        self.timeReferenceSeconds = timeReferenceSeconds ?? origin.secondsSinceMidnight
        queue = DispatchQueue(label: "wav.\(url.lastPathComponent)", qos: .userInitiated)
    }

    public func append(_ sample: CMSampleBuffer) {
        nonisolated(unsafe) let sample = sample   // immutable once delivered; only read from here on
        queue.async { [self] in
            guard !finished, failure == nil else { return }
            // The first error ends the file: retrying every buffer would only repeat it, and what is on disk is valid.
            do { try write(sample) } catch { fail(error) }
        }
    }

    private func fail(_ error: Error) {
        let text = (error as NSError).localizedFailureReason ?? (error as? SnatchError)?.description ?? error.localizedDescription
        _failure.mutate { if $0 == nil { $0 = text } }
        patchHeader()
    }

    private func write(_ sample: CMSampleBuffer) throws {
        guard let fmt = sample.formatDescription, let src = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { return }
        let frames = CMSampleBufferGetNumSamples(sample)
        let pts = sample.presentationTimeStamp
        summary.clock.record(pts: pts, frames: frames, sampleRate: src.mSampleRate)

        if handle == nil {
            // Drop buffers that end before t0.
            let end = pts + CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(src.mSampleRate))
            guard end > origin.host else { return }
            try open(src)
        }

        var data = try interleavedBytes(sample, src: src, frames: frames)

        // Keep the file on the take timeline: frame f is at t0 + f/sr. A buffer that starts later than the next
        // expected frame leaves a hole (filled with silence); one that starts earlier overlaps (trimmed).
        let frameBytes = outBytesPerSample * channels
        let written = Int(dataBytes) / frameBytes
        let offset = Int(((pts - origin.host).seconds * src.mSampleRate).rounded()) - written
        if offset > 1 {
            if written == 0 { summary.paddedFrames = offset } else { summary.gapFrames += offset }
            try writeSilence(UInt64(offset * frameBytes))
        } else if offset < -1 {
            let n = min(-offset, frames)
            summary.trimmedFrames += n
            data = data.dropFirst(n * frameBytes)
        }
        try handle?.write(contentsOf: data)
        dataBytes += UInt64(data.count)
        let now = Date()
        if now.timeIntervalSince(lastPatch) > 1 { patchHeader(); lastPatch = now }
        if now.timeIntervalSince(lastSync) > 5 { try? handle?.synchronize(); lastSync = now }
    }

    /// Zeros in chunks: a long hole (a mic that was away for minutes) must not allocate it all at once.
    private func writeSilence(_ bytes: UInt64) throws {
        var left = bytes
        let chunk = Data(count: 1 << 20)
        while left > 0 {
            let n = min(left, UInt64(chunk.count))
            try handle?.write(contentsOf: n == UInt64(chunk.count) ? chunk : chunk.prefix(Int(n)))
            dataBytes += n
            left -= n
        }
    }

    /// Converts the buffer to interleaved little-endian bytes in the output sample format.
    private func interleavedBytes(_ sample: CMSampleBuffer, src: AudioStreamBasicDescription, frames: Int) throws -> Data {
        var blockBuffer: CMBlockBuffer?
        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
                                                                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: listSize,
                                                                         blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                         flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuffer)
        guard st == noErr else { throw SnatchError.writer("audio buffer list \(st)") }
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        let nonInterleaved = src.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let inBytes = Int(src.mBitsPerChannel / 8)
        if !nonInterleaved || buffers.count == 1 {
            guard let p = buffers[0].mData else { return Data() }
            return Data(bytes: p, count: Int(buffers[0].mDataByteSize))
        }
        var out = Data(count: frames * buffers.count * inBytes)
        out.withUnsafeMutableBytes { dst in
            for (c, b) in buffers.enumerated() {
                guard let p = b.mData else { continue }
                for f in 0..<frames {
                    memcpy(dst.baseAddress! + (f * buffers.count + c) * inBytes, p + f * inBytes, inBytes)
                }
            }
        }
        return out
    }

    private func open(_ src: AudioStreamBasicDescription) throws {
        guard src.mChannelsPerFrame > 0, src.mBitsPerChannel >= 8, src.mSampleRate > 0 else { throw SnatchError.writer("unusable audio format") }
        asbd = src
        channels = Int(src.mChannelsPerFrame)
        outBytesPerSample = Int(src.mBitsPerChannel / 8)
        summary.sampleRate = src.mSampleRate
        let isFloat = src.mFormatFlags & kAudioFormatFlagIsFloat != 0
        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)

        var h = Data()
        func u16(_ v: UInt16) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 2)) }
        func u32(_ v: UInt32) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 4)) }
        func ascii(_ s: String, _ len: Int) { var d = Data(s.utf8.prefix(len)); d.append(Data(count: len - d.count)); h.append(d) }

        let sr = UInt32(src.mSampleRate)
        let bits = UInt16(src.mBitsPerChannel)
        let blockAlign = UInt16(channels * outBytesPerSample)
        ascii("RIFF", 4); u32(0); ascii("WAVE", 4)
        // Room for a ds64 chunk: past 4 GiB the 32-bit sizes cannot hold the length and the file becomes RF64.
        ascii("JUNK", 4); u32(UInt32(Self.ds64Bytes)); h.append(Data(count: Self.ds64Bytes))
        ascii("fmt ", 4); u32(16); u16(isFloat ? 3 : 1); u16(UInt16(channels)); u32(sr); u32(sr * UInt32(blockAlign)); u16(blockAlign); u16(bits)

        // bext: Broadcast WAV extension with TimeReference = samples since midnight at t0.
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"; let date = df.string(from: origin.wall)
        df.dateFormat = "HH:mm:ss"; let time = df.string(from: origin.wall)
        let timeRef = UInt64(max(0, (timeReferenceSeconds * src.mSampleRate).rounded()))
        ascii("bext", 4); u32(602)
        ascii("Snatch Cam take", 256); ascii("Snatch Cam", 32); ascii("", 32); ascii(date, 10); ascii(time, 8)
        u32(UInt32(timeRef & 0xFFFF_FFFF)); u32(UInt32(timeRef >> 32)); u16(1)
        h.append(Data(count: 64 + 10 + 180))

        ascii("data", 4)
        dataSizeOffset = UInt64(h.count)
        u32(0)
        try handle?.write(contentsOf: h)
        summary.wroteFile = true
    }

    static let ds64Bytes = 28

    /// Writes the RIFF and data sizes for `dataBytes` of audio whose data size field is at `dataSizeOffset`.
    /// Sizes that fit 32 bits make a plain WAV. Larger ones make RF64 when the file has the reserved chunk after
    /// "WAVE" (`hasReserve`); without it both sizes are set to 0xFFFFFFFF, which readers take as "to the end".
    static func patchSizes(_ h: FileHandle, dataSizeOffset: UInt64, dataBytes: UInt64, blockAlign: Int, hasReserve: Bool) throws {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: MemoryLayout<T>.size) }
        // An odd data chunk is followed by one pad byte, which the RIFF size counts.
        let riffSize = dataSizeOffset + 4 + dataBytes + (dataBytes & 1) - 8
        let small = UInt32(exactly: riffSize)
        var head = Data((small != nil || !hasReserve ? "RIFF" : "RF64").utf8)
        head.append(le(small ?? UInt32.max))
        try h.seek(toOffset: 0); try h.write(contentsOf: head)
        if hasReserve {
            var chunk = Data((small != nil ? "JUNK" : "ds64").utf8)
            chunk.append(le(UInt32(ds64Bytes)))
            if small != nil { chunk.append(Data(count: ds64Bytes)) }
            else { chunk.append(le(riffSize)); chunk.append(le(dataBytes)); chunk.append(le(dataBytes / UInt64(max(1, blockAlign)))); chunk.append(le(UInt32(0))) }
            try h.seek(toOffset: 12); try h.write(contentsOf: chunk)
        }
        try h.seek(toOffset: dataSizeOffset)
        try h.write(contentsOf: le(small != nil ? UInt32(truncatingIfNeeded: dataBytes) : UInt32.max))
    }

    private func patchHeader() {
        guard let handle else { return }
        try? Self.patchSizes(handle, dataSizeOffset: dataSizeOffset, dataBytes: dataBytes, blockAlign: outBytesPerSample * channels, hasReserve: true)
        _ = try? handle.seekToEnd()
    }

    /// Ends the file exactly at `end` (host time): later audio is cut, a short file is padded with silence.
    public func finish(at end: CMTime) -> Summary {
        queue.sync {
            guard !finished else { return summary }
            finished = true
            if handle != nil, channels > 0, failure == nil {
                let frameBytes = UInt64(outBytesPerSample * channels)
                let want = UInt64(max(0, ((end - origin.host).seconds * asbd.mSampleRate).rounded())) * frameBytes
                do {
                    if dataBytes > want {
                        try handle?.truncate(atOffset: dataSizeOffset + 4 + want)
                        dataBytes = want
                    } else if dataBytes < want {
                        summary.tailPaddedFrames = Int((want - dataBytes) / frameBytes)
                        try handle?.seekToEnd()
                        try writeSilence(want - dataBytes)
                    }
                    if dataBytes & 1 == 1 { try handle?.seekToEnd(); try handle?.write(contentsOf: Data(count: 1)) }
                } catch { fail(error) }
            }
            patchHeader()
            try? handle?.synchronize()
            try? handle?.close()
            handle = nil
            summary.failure = failure
            return summary
        }
    }

    /// Abandons the file (a take that failed to start): closes and deletes it.
    public func cancel() {
        queue.sync {
            finished = true
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: url)
        }
    }
}
