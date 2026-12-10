import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

public enum VideoCodec: String, Sendable, Codable { case hevc, h264, proresProxy, proresLT }

public struct VideoSpec: Sendable {
    public var codec: VideoCodec = .hevc
    public var width: Int
    public var height: Int
    public var fps: Double
    public var bitrate: Int
    public var tenBit: Bool
    public init(width: Int, height: Int, fps: Double, bitrate: Int, tenBit: Bool) {
        self.width = width; self.height = height; self.fps = fps; self.bitrate = bitrate; self.tenBit = tenBit
    }
}

public struct VideoWriterStats: Codable, Sendable {
    public var framesWritten = 0
    /// Frames the encoder could not accept in real time. Must stay 0.
    public var framesDroppedAtWriter = 0
    public var audioBuffersWritten: [String: Int] = [:]
    public var audioBuffersDropped: [String: Int] = [:]
    public var lastPTSSeconds: Double = 0
    /// Times the encoder was briefly not ready and we waited instead of dropping.
    public var encoderStalls = 0
    public var longestStallMs = 0
    /// Why the file stopped being written mid-take (disk full, encoder error); nil when it never did.
    public var failure: String?
    /// Seconds into the take when it failed.
    public var failedAtSeconds: Double?
    /// Video frames that arrived after the failure and could not be written.
    public var framesLostAfterFailure = 0
    /// Silence appended to an embedded audio track where its source skipped ahead (a long dropout), in frames.
    public var audioSilenceFrames: [String: Int] = [:]
}

/// One fragmented QuickTime movie: HEVC video, optional LPCM audio tracks, and a timecode track.
/// Fragments are flushed every 2 s, so a crash loses at most ~2 s and the file stays playable.
public final class VideoFileWriter: @unchecked Sendable {
    public let url: URL
    let writer: AVAssetWriter
    let video: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    var audio: [String: AVAssetWriterInput] = [:]
    let queue: DispatchQueue
    let origin: TakeOrigin
    private let _stats = Locked(VideoWriterStats())
    public var stats: VideoWriterStats { _stats.value }
    /// Video frames handed to this writer (written or not). queued − written − dropped = encoder backlog.
    private let _queued = Locked(0)
    public var backlog: Int { let s = stats; return max(0, _queued.value - s.framesWritten - s.framesDroppedAtWriter) }
    private var finished = false
    /// Where each audio track's next sample belongs. AVAssetWriter closes up a jump in timestamps (audio at 0–1 s
    /// and 3–4 s makes a 2 s track), so a jump has to be filled with real silence to keep the track on the timeline.
    private var audioNext: [String: CMTime] = [:]

    public init(url: URL, spec: VideoSpec, audioTracks: [(name: String, channels: Int)], origin: TakeOrigin, fragmentSeconds: Double = 2) throws {
        self.url = url
        self.origin = origin
        guard spec.fps >= 1, spec.width > 0, spec.height > 0 else {
            throw SnatchError.writer("\(url.lastPathComponent): unusable video format \(spec.width)×\(spec.height) at \(spec.fps) fps")
        }
        queue = DispatchQueue(label: "writer.\(url.lastPathComponent)", qos: .userInitiated)
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: fragmentSeconds, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        let codecType: AVVideoCodecType = switch spec.codec {
        case .hevc: .hevc
        case .h264: .h264
        case .proresProxy: .proRes422Proxy
        case .proresLT: .proRes422LT
        }
        let isProRes = spec.codec == .proresProxy || spec.codec == .proresLT
        let profile: String = spec.codec == .h264 ? AVVideoProfileLevelH264HighAutoLevel
            : (spec.tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : kVTProfileLevel_HEVC_Main_AutoLevel as String)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: spec.bitrate,
            AVVideoExpectedSourceFrameRateKey: spec.fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 1.0,
            AVVideoAllowFrameReorderingKey: false,
            AVVideoProfileLevelKey: profile,
        ]
        if isProRes { compression = [:] }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: spec.width,
            AVVideoHeightKey: spec.height,
            AVVideoCompressionPropertiesKey: compression as Any,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(video) else { throw SnatchError.writer("cannot add video input to \(url.lastPathComponent)") }
        writer.add(video)

        for t in audioTracks {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.lpcmSettings(channels: t.channels))
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw SnatchError.writer("cannot add audio track \(t.name)") }
            writer.add(input)
            audio[t.name] = input
        }

        // Timecode track (time of day at take start), associated with the video track.
        // Non-drop timecode counts whole frames per label second; at NTSC rates each frame lasts 1001/(n·1000) s.
        // Only true NTSC rates get the 1001 divisor: 7.5 or 12.5 fps are not 29.97's cousins.
        let tcFPS = max(1, Int(spec.fps.rounded()))
        let ntsc = TakeSession.isNTSC(spec.fps)
        let tcDuration = ntsc ? CMTime(value: 1001, timescale: CMTimeScale(tcFPS * 1000)) : CMTime(value: 1, timescale: CMTimeScale(tcFPS))
        let (tcInput, tcSample) = try Self.makeTimecode(origin: origin, fps: tcFPS, frameDuration: tcDuration,
                                                        frameNumber: origin.timecodeFrame(rate: ntsc ? Double(tcFPS) * 1000 / 1001 : Double(tcFPS)))
        guard writer.canAdd(tcInput) else { throw SnatchError.writer("cannot add timecode track") }
        writer.add(tcInput)
        video.addTrackAssociation(withTrackOf: tcInput, type: AVAssetTrack.AssociationType.timecode.rawValue)

        guard writer.startWriting() else { throw SnatchError.writer(writer.error?.localizedDescription ?? "startWriting failed") }
        writer.startSession(atSourceTime: origin.host)
        tcInput.append(tcSample)
        tcInput.markAsFinished()
    }

    static func lpcmSettings(channels: Int) -> [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
        ]
    }

    static func makeTimecode(origin: TakeOrigin, fps: Int, frameDuration: CMTime, frameNumber: Int) throws -> (AVAssetWriterInput, CMSampleBuffer) {
        var fmt: CMTimeCodeFormatDescription?
        var st = CMTimeCodeFormatDescriptionCreate(allocator: nil, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                                                   frameDuration: frameDuration, frameQuanta: UInt32(fps),
                                                   flags: kCMTimeCodeFlag_24HourMax, extensions: nil, formatDescriptionOut: &fmt)
        guard st == noErr, let fmt else { throw SnatchError.writer("timecode format \(st)") }
        var frameNumber = Int32(truncatingIfNeeded: frameNumber).bigEndian
        var block: CMBlockBuffer?
        st = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 4, blockAllocator: nil, customBlockSource: nil,
                                                offsetToData: 0, dataLength: 4, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard st == noErr, let block else { throw SnatchError.writer("timecode block \(st)") }
        CMBlockBufferReplaceDataBytes(with: &frameNumber, blockBuffer: block, offsetIntoDestination: 0, dataLength: 4)
        var timing = CMSampleTimingInfo(duration: frameDuration, presentationTimeStamp: origin.host, decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        st = CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                                  formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard st == noErr, let sample else { throw SnatchError.writer("timecode sample \(st)") }
        let input = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: fmt)
        input.expectsMediaDataInRealTime = true
        return (input, sample)
    }

    /// Set on the writer queue once the first frame is in.
    private var wroteFirstFrame = false

    /// Notes the first time the file stops accepting data, so the take can warn at once instead of at stop.
    /// Call on the writer queue. Returns false when the writer is no longer writing.
    private func stillWriting(at pts: CMTime? = nil) -> Bool {
        if writer.status == .writing { return true }
        let reason = writer.error.map { ($0 as NSError).localizedFailureReason ?? $0.localizedDescription } ?? "the file stopped accepting data"
        let t = pts.map { max(0, ($0 - origin.host).seconds) }
        _stats.mutate { if $0.failure == nil { $0.failure = reason; $0.failedAtSeconds = t ?? $0.lastPTSSeconds } }
        return false
    }

    public func appendVideo(_ pixelBuffer: CVPixelBuffer, at pts: CMTime) {
        // Capture hands the frame over and never touches it again, so crossing to the writer queue is safe.
        nonisolated(unsafe) let pixelBuffer = pixelBuffer
        _queued.mutate { $0 += 1 }
        queue.async { [self] in
            guard !finished, pts >= origin.host else { _queued.mutate { $0 -= 1 }; return }
            guard stillWriting(at: pts) else { _queued.mutate { $0 -= 1 }; _stats.mutate { $0.framesLostAfterFailure += 1 }; return }
            // A camera's first frame lands a little after t0 (up to one frame). Without a frame at exactly t0 the track
            // starts with a gap: players show black at 0:00 and editors a black first frame. Hold the first frame from t0.
            if !wroteFirstFrame {
                wroteFirstFrame = true
                let gap = (pts - origin.host).seconds
                if gap > 0.0005, gap < 1, waitUntilReady(video), adaptor.append(pixelBuffer, withPresentationTime: origin.host) {
                    // One frame was handed in but two are written: count both, or the backlog reads −1 for the whole take.
                    _queued.mutate { $0 += 1 }
                    _stats.mutate { $0.framesWritten += 1 }
                }
            }
            if waitUntilReady(video), adaptor.append(pixelBuffer, withPresentationTime: pts) {
                let t = (pts - origin.host).seconds
                _stats.mutate { $0.framesWritten += 1; $0.lastPTSSeconds = t }
            } else if stillWriting(at: pts) {
                _stats.mutate { $0.framesDroppedAtWriter += 1 }
            } else {
                _queued.mutate { $0 -= 1 }
                _stats.mutate { $0.framesLostAfterFailure += 1 }
            }
        }
    }

    public func appendAudio(_ sample: CMSampleBuffer, track: String) {
        nonisolated(unsafe) let sample = sample   // immutable once delivered; only read from here on
        queue.async { [self] in
            guard !finished, let input = audio[track], stillWriting() else { return }
            let pts = sample.presentationTimeStamp
            let frames = CMSampleBufferGetNumSamples(sample)
            guard let fmt = sample.formatDescription, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee, asbd.mSampleRate > 0 else { return }
            let end = pts + CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(asbd.mSampleRate))
            guard end > origin.host else { return }
            // The source skipped ahead (a dropout longer than the drift corrector fills in place): write the silence.
            if let next = audioNext[track] {
                var at = next
                var missing = Int(((pts - next).seconds * asbd.mSampleRate).rounded())
                while missing > 1 {
                    let n = min(missing, Int(asbd.mSampleRate / 2))
                    guard let quiet = SystemAudioTap.silentBuffer(frames: n, pts: at, asbd: asbd, format: fmt), waitUntilReady(input), input.append(quiet) else { break }
                    _stats.mutate { $0.audioSilenceFrames[track, default: 0] += n }
                    at = at + CMTime(value: CMTimeValue(n), timescale: CMTimeScale(asbd.mSampleRate))
                    missing -= n
                }
            }
            if waitUntilReady(input), input.append(sample) {
                _stats.mutate { $0.audioBuffersWritten[track, default: 0] += 1 }
                audioNext[track] = end
            } else if stillWriting() {
                _stats.mutate { $0.audioBuffersDropped[track, default: 0] += 1 }
            }
        }
    }

    /// Never drop because the encoder is momentarily busy (e.g. 5K HEVC warm-up): wait up to 2 s on the writer queue.
    /// Capture queues are separate, so waiting here only delays writing; the timeline stays continuous.
    private func waitUntilReady(_ input: AVAssetWriterInput) -> Bool {
        if input.isReadyForMoreMediaData { return true }
        let start = DispatchTime.now()
        while !input.isReadyForMoreMediaData {
            let ms = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
            if ms > 2000 || writer.status != .writing { return false }
            usleep(500)
        }
        let ms = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
        _stats.mutate { $0.encoderStalls += 1; $0.longestStallMs = max($0.longestStallMs, ms) }
        return true
    }

    /// Closes the movie at `end`. Safe to call twice, and on a writer that already failed (which throws its error:
    /// ending the session of a writer that is not writing raises an exception).
    public func finish(at end: CMTime) async throws -> VideoWriterStats {
        let canFinish: Bool = queue.sync {
            guard !finished else { return false }
            finished = true
            guard stillWriting() else { return false }
            video.markAsFinished()
            audio.values.forEach { $0.markAsFinished() }
            // A take stopped before t0 has nothing in it; the session cannot end before it starts.
            writer.endSession(atSourceTime: max(end, origin.host))
            return true
        }
        if canFinish { await writer.finishWriting() }
        if writer.status == .failed, let e = writer.error { _stats.mutate { if $0.failure == nil { $0.failure = e.localizedDescription } } }
        return stats
    }

    /// Abandons the file (a take that failed to start): stops writing and deletes it.
    public func cancel() {
        queue.sync {
            finished = true
            if writer.status == .writing { writer.cancelWriting() }
        }
        try? FileManager.default.removeItem(at: url)
    }
}

public enum SnatchError: Error, CustomStringConvertible {
    case writer(String), capture(String), notFound(String), permission(String)
    /// A take that was stopped before it began: nothing was recorded and nothing is left of it. Not a failure.
    case cancelled(String)
    public var description: String {
        switch self {
        case .cancelled(let s): "cancelled: \(s)"
        case .writer(let s): "writer: \(s)"
        case .capture(let s): "capture: \(s)"
        case .notFound(let s): "not found: \(s)"
        case .permission(let s): "permission: \(s)"
        }
    }
}
