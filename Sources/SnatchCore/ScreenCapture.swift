import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import VideoToolbox

public struct ScreenCaptureStats: Codable, Sendable {
    public var framesDelivered = 0
    /// Slots filled by repeating the previous frame because the screen didn't change. Normal, not a drop.
    public var framesRepeated = 0
    /// Slots that had no frame to write at all. Must stay 0.
    public var slotsMissed = 0
    public var slotsEmitted = 0
    /// Our copy pool was full, so a frame was written straight from ScreenCaptureKit's buffer (risks starving it).
    public var copyPoolExhausted = 0
    /// 10, or 8 when 10 was asked for and ScreenCaptureKit would not start with it (it refuses 10-bit on some Macs
    /// and displays, such as an Intel MacBook Pro driving an SDR monitor). nil in reports from before this was kept.
    public var bitDepth: Int?
}

/// Captures one display with ScreenCaptureKit and turns its change-driven frames into a constant frame rate.
/// The pacer emits exactly one frame per 1/fps slot measured from the take origin, repeating the last frame when idle.
public final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    public let width: Int
    public let height: Int
    public let fps: Int32
    /// Exact slot length: 1/fps, or 1001/(fps·1000) to match an NTSC-rate camera (29.97, 59.94).
    public let frameDuration: CMTime
    let queue = DispatchQueue(label: "screen.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var latest: CVPixelBuffer?
    private var sink: VideoFileWriter?
    private var origin: TakeOrigin?
    private var nextSlot: Int64 = 0
    private var timer: DispatchSourceTimer?
    private var lastEmitted: CVPixelBuffer?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    /// Frames we may hold while the encoder is busy. ScreenCaptureKit itself only has 8 buffers.
    let copyPoolSize = 12
    private let _stats = Locked(ScreenCaptureStats())
    private let _latestPublic = Locked<CVPixelBuffer?>(nil)
    /// The newest frame (for previews). Safe from any thread.
    public var latestFrame: CVPixelBuffer? { _latestPublic.value }
    public var stats: ScreenCaptureStats { _stats.value }
    private let _failure = Locked<String?>(nil)
    /// Why the stream stopped on its own ("Stop sharing" in the menu bar, the display unplugged or asleep). From
    /// then on the pacer can only repeat the last picture.
    public var failure: String? { _failure.value }
    private let _firstFrameAt = Locked<CMTime?>(nil)
    public var firstFrameAt: CMTime? { _firstFrameAt.value }
    /// Set while we stop the stream ourselves, so that is not mistaken for a failure.
    private let stopping = Locked(false)

    /// Whether frames are 10-bit. Asked for at init; false after `start` if the stream would only start in 8-bit.
    public private(set) var tenBit: Bool
    public init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int32 = 60, ntsc: Bool = false, tenBit: Bool = true) {
        self.displayID = displayID; self.width = width; self.height = height; self.fps = fps; self.tenBit = tenBit
        frameDuration = ntsc ? CMTime(value: 1001, timescale: fps * 1000) : CMTime(value: 1, timescale: fps)
    }

    public func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw SnatchError.notFound("the display is asleep or disconnected (id \(displayID))")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        do {
            try await start(filter, tenBit: tenBit)
        } catch where tenBit {
            // "Start stream failed / The stream is nil": the 10-bit format isn't available here. 8-bit is.
            try await start(filter, tenBit: false)
            tenBit = false
        }
        _stats.mutate { $0.bitDepth = tenBit ? 10 : 8 }
    }

    private func start(_ filter: SCContentFilter, tenBit: Bool) async throws {
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        cfg.pixelFormat = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.colorSpaceName = CGColorSpace.itur_709
        cfg.queueDepth = 8
        cfg.showsCursor = true
        cfg.capturesAudio = false
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    /// Begins writing at the take origin. Frames before t0 are pre-roll and only update `latest`.
    public func attach(_ writer: VideoFileWriter, origin: TakeOrigin) {
        queue.sync {
            sink = writer
            self.origin = origin
            nextSlot = 0
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let interval = frameDuration.seconds / 2
            t.schedule(deadline: .now(), repeating: interval, leeway: .microseconds(500))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                // Fill idle slots, lagging 2 frames behind now so a late-arriving real frame still wins its slot.
                self.emit(upTo: HostClock.now() - CMTimeMultiply(self.frameDuration, multiplier: 2))
            }
            t.resume()
            timer = t
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let infos = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = infos.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        _stats.mutate { $0.framesDelivered += 1 }
        _firstFrameAt.mutate { if $0 == nil { $0 = HostClock.now() } }
        let frame = copyOut(pb) ?? pb
        _latestPublic.mutate { $0 = frame }
        // Slots strictly before this frame's time get the previous image.
        emit(upTo: sb.presentationTimeStamp - CMTime(value: 1, timescale: 1_000_000))
        latest = frame
    }

    /// Copies a frame out of ScreenCaptureKit's small buffer pool (GPU blit) so encoder stalls never starve capture.
    private func copyOut(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        }
        if pool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: CVPixelBufferGetPixelFormatType(src),
                kCVPixelBufferWidthKey as String: CVPixelBufferGetWidth(src),
                kCVPixelBufferHeightKey as String: CVPixelBufferGetHeight(src),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let transfer, let pool else { return nil }
        var dst: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: copyPoolSize] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &dst) == kCVReturnSuccess, let dst else {
            _stats.mutate { $0.copyPoolExhausted += 1 }
            return nil
        }
        guard VTPixelTransferSessionTransferImage(transfer, from: src, to: dst) == noErr else { return nil }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    private func slotTime(_ n: Int64) -> CMTime? {
        origin.map { $0.host + CMTimeMultiply(frameDuration, multiplier: Int32(n)) }
    }

    private func emit(upTo t: CMTime) {
        guard let sink else { return }
        while let slot = slotTime(nextSlot), slot <= t {
            if let pb = latest {
                sink.appendVideo(pb, at: slot)
                let repeated = pb === lastEmitted
                _stats.mutate { $0.slotsEmitted += 1; if repeated { $0.framesRepeated += 1 } }
                lastEmitted = pb
            } else {
                _stats.mutate { $0.slotsMissed += 1 }
            }
            nextSlot += 1
        }
    }

    /// Stops writing without stopping the stream (a take that failed to start: monitoring carries on).
    public func detach() {
        queue.sync {
            timer?.cancel(); timer = nil
            sink = nil; origin = nil
            lastEmitted = nil
        }
    }

    /// Stops writing at `end` (filling any remaining slots) and stops the stream.
    public func stop(at end: CMTime) async {
        stopping.mutate { $0 = true }
        queue.sync {
            emit(upTo: end - CMTime(value: 1, timescale: 1_000_000))
            timer?.cancel(); timer = nil
            sink = nil
            lastEmitted = nil
        }
        _latestPublic.mutate { $0 = nil }
        try? await stream?.stopCapture()
        stream = nil
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        transfer = nil; pool = nil
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !stopping.value else { return }
        let ns = error as NSError
        // -3817: the user chose "Stop sharing" in the menu bar.
        let why = ns.domain == SCStreamErrorDomain && ns.code == -3817 ? "screen sharing was stopped from the menu bar" : "screen capture stopped (\(ns.localizedDescription))"
        _failure.mutate { if $0 == nil { $0 = why } }
    }
}
