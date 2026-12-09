import AVFoundation
import CoreMedia
import Foundation

/// Crash-safe Broadcast WAV writer.
/// - Header sizes are patched every second, so a killed process leaves a valid file.
/// - The first sample is aligned to the take origin (silence-padded or trimmed), so every WAV starts exactly at t0.
/// - A `bext` chunk carries the time-of-day reference, so Resolve can sync by timecode.
public final class WavWriter: @unchecked Sendable {
    public let url: URL
    let origin: TakeOrigin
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
    public private(set) var clock = AudioClockStats()
    public private(set) var paddedFrames = 0
    public private(set) var trimmedFrames = 0
    /// Silence written into holes after the start (e.g. idle system audio). Normal for taps, not for mics.
    public private(set) var gapFrames = 0

    public init(url: URL, origin: TakeOrigin) {
        self.url = url
        self.origin = origin
        queue = DispatchQueue(label: "wav.\(url.lastPathComponent)", qos: .userInitiated)
    }

    public func append(_ sample: CMSampleBuffer) {
        queue.async { [self] in
            guard !finished else { return }
            do { try write(sample) } catch { FileHandle.standardError.write(Data("wav \(url.lastPathComponent): \(error)\n".utf8)) }
        }
    }

    private func write(_ sample: CMSampleBuffer) throws {
        guard let fmt = sample.formatDescription, let src = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { return }
        let frames = CMSampleBufferGetNumSamples(sample)
        let pts = sample.presentationTimeStamp
        clock.record(pts: pts, frames: frames, sampleRate: src.mSampleRate)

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
            if written == 0 { paddedFrames = offset } else { gapFrames += offset }
            handle?.write(Data(count: offset * frameBytes))
            dataBytes += UInt64(offset * frameBytes)
        } else if offset < -1 {
            let n = min(-offset, frames)
            trimmedFrames += n
            data = data.dropFirst(n * frameBytes)
        }
        handle?.write(data)
        dataBytes += UInt64(data.count)
        let now = Date()
        if now.timeIntervalSince(lastPatch) > 1 { patchHeader(); lastPatch = now }
        if now.timeIntervalSince(lastSync) > 5 { try? handle?.synchronize(); lastSync = now }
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
        asbd = src
        let nonInterleaved = src.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        channels = Int(src.mChannelsPerFrame)
        outBytesPerSample = Int(src.mBitsPerChannel / 8)
        _ = nonInterleaved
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
        ascii("fmt ", 4); u32(16); u16(isFloat ? 3 : 1); u16(UInt16(channels)); u32(sr); u32(sr * UInt32(blockAlign)); u16(blockAlign); u16(bits)

        // bext: Broadcast WAV extension with TimeReference = samples since midnight at t0.
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"; let date = df.string(from: origin.wall)
        df.dateFormat = "HH:mm:ss"; let time = df.string(from: origin.wall)
        let timeRef = UInt64(origin.secondsSinceMidnight * src.mSampleRate)
        ascii("bext", 4); u32(602)
        ascii("Snatch Cam take", 256); ascii("Snatch Cam", 32); ascii("", 32); ascii(date, 10); ascii(time, 8)
        u32(UInt32(timeRef & 0xFFFF_FFFF)); u32(UInt32(timeRef >> 32)); u16(1)
        h.append(Data(count: 64 + 10 + 180))

        ascii("data", 4)
        dataSizeOffset = UInt64(h.count)
        u32(0)
        handle?.write(h)
    }

    private func patchHeader() {
        guard let handle else { return }
        let dataStart = dataSizeOffset + 4
        let fileSize = dataStart + dataBytes
        var riff = UInt32(truncatingIfNeeded: fileSize - 8).littleEndian
        var data = UInt32(truncatingIfNeeded: dataBytes).littleEndian
        try? handle.seek(toOffset: 4); handle.write(Data(bytes: &riff, count: 4))
        try? handle.seek(toOffset: dataSizeOffset); handle.write(Data(bytes: &data, count: 4))
        try? handle.seekToEnd()
    }

    /// Ends the file exactly at `end` (host time): later audio is cut, a short file is padded with silence.
    public func finish(at end: CMTime) -> AudioClockStats {
        queue.sync {
            finished = true
            if handle != nil, channels > 0 {
                let frameBytes = UInt64(outBytesPerSample * channels)
                let want = UInt64(max(0, ((end - origin.host).seconds * asbd.mSampleRate).rounded())) * frameBytes
                if dataBytes > want {
                    try? handle?.truncate(atOffset: dataSizeOffset + 4 + want)
                } else if dataBytes < want {
                    try? handle?.seekToEnd()
                    handle?.write(Data(count: Int(want - dataBytes)))
                }
                dataBytes = want
            }
            patchHeader()
            try? handle?.synchronize()
            try? handle?.close()
            handle = nil
            return clock
        }
    }
}
