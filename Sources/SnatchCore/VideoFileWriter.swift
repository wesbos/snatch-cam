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
    public var backlog: Int { let s = stats; return _queued.value - s.framesWritten - s.framesDroppedAtWriter }
    private var finished = false

    public init(url: URL, spec: VideoSpec, audioTracks: [(name: String, channels: Int)], origin: TakeOrigin, fragmentSeconds: Double = 2) throws {
        self.url = url
        self.origin = origin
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
        let tcFPS = Int(spec.fps.rounded())
        let ntsc = abs(spec.fps - Double(tcFPS)) > 0.001
        let tcDuration = ntsc ? CMTime(value: 1001, timescale: CMTimeScale(tcFPS * 1000)) : CMTime(value: 1, timescale: CMTimeScale(tcFPS))
        let (tcInput, tcSample) = try Self.makeTimecode(origin: origin, fps: tcFPS, frameDuration: tcDuration)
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

    static func makeTimecode(origin: TakeOrigin, fps: Int, frameDuration: CMTime) throws -> (AVAssetWriterInput, CMSampleBuffer) {
        var fmt: CMTimeCodeFormatDescription?
        var st = CMTimeCodeFormatDescriptionCreate(allocator: nil, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                                                   frameDuration: frameDuration, frameQuanta: UInt32(fps),
                                                   flags: kCMTimeCodeFlag_24HourMax, extensions: nil, formatDescriptionOut: &fmt)
        guard st == noErr, let fmt else { throw SnatchError.writer("timecode format \(st)") }
        var frameNumber = Int32(Int(origin.secondsSinceMidnight * Double(fps))).bigEndian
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

    public func appendVideo(_ pixelBuffer: CVPixelBuffer, at pts: CMTime) {
        _queued.mutate { $0 += 1 }
        queue.async { [self] in
            guard !finished, pts >= origin.host, writer.status == .writing else { _queued.mutate { $0 -= 1 }; return }
            // A camera's first frame lands a little after t0 (up to one frame). Without a frame at exactly t0 the track
            // starts with a gap: players show black at 0:00 and editors a black first frame. Hold the first frame from t0.
            if !wroteFirstFrame {
                wroteFirstFrame = true
                let gap = (pts - origin.host).seconds
                if gap > 0.0005, gap < 1, waitUntilReady(video), adaptor.append(pixelBuffer, withPresentationTime: origin.host) {
                    _stats.mutate { $0.framesWritten += 1 }
                }
            }
            if waitUntilReady(video), adaptor.append(pixelBuffer, withPresentationTime: pts) {
                let t = (pts - origin.host).seconds
                _stats.mutate { $0.framesWritten += 1; $0.lastPTSSeconds = t }
            } else {
                _stats.mutate { $0.framesDroppedAtWriter += 1 }
            }
        }
    }

    public func appendAudio(_ sample: CMSampleBuffer, track: String) {
        queue.async { [self] in
            guard !finished, let input = audio[track], writer.status == .writing else { return }
            let end = sample.presentationTimeStamp + sample.duration
            guard end > origin.host else { return }
            if waitUntilReady(input), input.append(sample) {
                _stats.mutate { $0.audioBuffersWritten[track, default: 0] += 1 }
            } else {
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

    public func finish(at end: CMTime) async throws -> VideoWriterStats {
        let snapshot: VideoWriterStats = queue.sync {
            finished = true
            video.markAsFinished()
            audio.values.forEach { $0.markAsFinished() }
            writer.endSession(atSourceTime: end)
            return stats
        }
        await writer.finishWriting()
        if writer.status == .failed { throw SnatchError.writer(writer.error?.localizedDescription ?? "finish failed") }
        return snapshot
    }
}

public enum SnatchError: Error, CustomStringConvertible {
    case writer(String), capture(String), notFound(String), permission(String)
    public var description: String {
        switch self {
        case .writer(let s): "writer: \(s)"
        case .capture(let s): "capture: \(s)"
        case .notFound(let s): "not found: \(s)"
        case .permission(let s): "permission: \(s)"
        }
    }
}
