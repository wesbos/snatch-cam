import AppKit
import AVFoundation
import CoreMedia
import Foundation

public struct CameraStats: Codable, Sendable {
    public var framesDelivered = 0
    /// Frames AVFoundation dropped before we saw them. Must stay 0.
    public var framesDroppedByCapture = 0
    public var fps: Double = 0
    public var width = 0
    public var height = 0
}

/// One AVCaptureSession holding an optional camera and an optional microphone, so both share a clock.
/// Sample timestamps are converted to the host clock before they reach any writer.
public final class DeviceCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let videoQueue = DispatchQueue(label: "camera.video", qos: .userInteractive)
    let audioQueue = DispatchQueue(label: "mic.audio", qos: .userInteractive)
    let videoOut = AVCaptureVideoDataOutput()
    let audioOut = AVCaptureAudioDataOutput()
    public private(set) var camera: AVCaptureDevice?
    public private(set) var mic: AVCaptureDevice?
    private let _camera = Locked(CameraStats())
    private let _latestFrame = Locked<CVPixelBuffer?>(nil)
    /// The most recent camera frame (for previews while recording).
    public var latestCameraFrame: CVPixelBuffer? { _latestFrame.value }
    public var cameraStats: CameraStats { _camera.value }
    /// Peak levels of the mic since the last read (for meters).
    public func takeMicLevels() -> AudioLevels? { corrector?.takeLevels() }
    public func takeMicMeter() -> [Double]? { corrector?.takeMeterPeaks() }
    public private(set) var micChannels = 2
    /// Locks mic samples to the host clock. Runs from the first buffer so the clock fit is warm by t0.
    private var corrector: DriftCorrector?
    public var micDrift: DriftStats? { audioQueue.sync { corrector?.stats } }

    /// When samples arrived, on the host clock. Written on the capture queues, read from anywhere.
    public struct Activity: Sendable {
        public var firstVideoAt: CMTime?
        public var lastVideoAt: CMTime?
        /// Timestamp of the newest camera frame.
        public var lastVideoPTS: CMTime?
        public var firstAudioAt: CMTime?
        public var lastAudioAt: CMTime?
        /// Where the corrected mic stream handed to the sinks ends.
        public var lastAudioEnd: CMTime?
    }
    private let _activity = Locked(Activity())
    public var activity: Activity { _activity.value }
    public var firstVideoAt: CMTime? { activity.firstVideoAt }
    public var firstAudioAt: CMTime? { activity.firstAudioAt }
    private let _failure = Locked<String?>(nil)
    /// Why the device stopped on its own (unplugged, taken by another app, a session error), once it has.
    public var failure: String? { _failure.value }
    private var observers: [NSObjectProtocol] = []
    private let lock = NSLock()
    private var videoSink: ((CVPixelBuffer, CMTime) -> Void)?
    private var audioSink: ((CMSampleBuffer) -> Void)?

    public init(cameraID: String?, micID: String?) throws {
        super.init()
        do { try setUp(cameraID: cameraID, micID: micID) } catch { throw Self.explain(error) }
    }

    /// AVFoundation's "Cannot Use <device>" (-11817) carries the pid of the app holding it: name that app.
    static func explain(_ error: Error) -> Error {
        let ns = error as NSError
        guard ns.domain == AVFoundationErrorDomain, ns.code == AVError.Code.deviceInUseByAnotherApplication.rawValue
                || ns.code == -11817 else { return error }
        let device = (ns.userInfo[AVErrorDeviceKey] as? AVCaptureDevice)?.localizedName ?? "the device"
        var app = "another app"
        if let pid = (ns.userInfo[AVErrorPIDKey] as? NSNumber)?.int32Value {
            if let running = NSRunningApplication(processIdentifier: pid) {
                app = "\(running.localizedName ?? running.bundleURL?.lastPathComponent ?? "pid \(pid)") (pid \(pid))"
            } else { app = "pid \(pid)" }
        }
        return SnatchError.capture("\(device) is in use by \(app). Quit it or stop it using the device, then try again. [\(ns.domain) \(ns.code)]")
    }

    private func setUp(cameraID: String?, micID: String?) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let cameraID {
            guard let d = AVCaptureDevice(uniqueID: cameraID) else { throw SnatchError.notFound("camera \(cameraID)") }
            camera = d
            let input = try AVCaptureDeviceInput(device: d)
            guard session.canAddInput(input) else { throw SnatchError.capture("cannot add camera input") }
            session.addInput(input)
            // Choose the format once the device is in the session: a format set before that can be replaced by the
            // session's preset. Then read back what the device really runs at; the writer is sized from it.
            var cs = CameraStats()
            try Self.selectBestFormat(d, stats: &cs)
            let dims = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
            cs.width = Int(dims.width); cs.height = Int(dims.height)
            let frame = d.activeVideoMinFrameDuration
            if frame.isValid, frame.value > 0 { cs.fps = Double(frame.timescale) / Double(frame.value) }
            guard cs.fps >= 1, cs.width > 0, cs.height > 0 else {
                throw SnatchError.capture("\(d.localizedName) reports no usable format (\(cs.width)×\(cs.height) at \(cs.fps) fps)")
            }
            _camera.mutate { $0 = cs }
            videoOut.alwaysDiscardsLateVideoFrames = false
            videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            videoOut.setSampleBufferDelegate(self, queue: videoQueue)
            guard session.canAddOutput(videoOut) else { throw SnatchError.capture("cannot add video output") }
            session.addOutput(videoOut)
        }

        if let micID {
            guard let d = AVCaptureDevice(uniqueID: micID) else { throw SnatchError.notFound("mic \(micID)") }
            mic = d
            let input = try AVCaptureDeviceInput(device: d)
            guard session.canAddInput(input) else { throw SnatchError.capture("cannot add mic input") }
            session.addInput(input)
            micChannels = min(2, max(1, Self.channelCount(of: input)))
            audioOut.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: micChannels,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            corrector = try DriftCorrector(sampleRate: 48_000, channels: micChannels)
            audioOut.setSampleBufferDelegate(self, queue: audioQueue)
            guard session.canAddOutput(audioOut) else { throw SnatchError.capture("cannot add audio output") }
            session.addOutput(audioOut)
        }
    }

    static func channelCount(of input: AVCaptureDeviceInput) -> Int {
        input.ports.filter { $0.mediaType == .audio }
            .compactMap { $0.formatDescription.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame } }
            .map(Int.init).max() ?? 2
    }

    /// Largest resolution, then highest frame rate up to 60.
    static func selectBestFormat(_ d: AVCaptureDevice, stats: inout CameraStats) throws {
        let best = d.formats.max { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription), db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            let pa = Int(da.width) * Int(da.height), pb = Int(db.width) * Int(db.height)
            if pa != pb { return pa < pb }
            let fa = a.videoSupportedFrameRateRanges.map(\.maxFrameRate).filter { $0 <= 60 }.max() ?? 0
            let fb = b.videoSupportedFrameRateRanges.map(\.maxFrameRate).filter { $0 <= 60 }.max() ?? 0
            return fa < fb
        }
        guard let best else { return }
        try d.lockForConfiguration()
        d.activeFormat = best
        // The fastest rate up to 60; a format that only runs faster (a 120 fps-only mode) uses its slowest range.
        let ranges = best.videoSupportedFrameRateRanges
        if let range = ranges.filter({ $0.maxFrameRate <= 60.01 }).max(by: { $0.maxFrameRate < $1.maxFrameRate }) ?? ranges.min(by: { $0.maxFrameRate < $1.maxFrameRate }) {
            d.activeVideoMinFrameDuration = range.minFrameDuration
            d.activeVideoMaxFrameDuration = range.minFrameDuration
            stats.fps = range.maxFrameRate
        }
        d.unlockForConfiguration()
        let dims = CMVideoFormatDescriptionGetDimensions(best.formatDescription)
        stats.width = Int(dims.width); stats.height = Int(dims.height)
    }

    public func start() {
        observe()
        session.startRunning()
    }

    public func stop() {
        // Our own stop is not a failure: stop listening first.
        let nc = NotificationCenter.default
        lock.lock(); let obs = observers; observers = []; lock.unlock()
        obs.forEach { nc.removeObserver($0) }
        _latestFrame.mutate { $0 = nil }
        setSinks(video: nil, audio: nil)
        session.stopRunning()
    }

    /// A device that dies mid-take just stops calling the delegate. These are the only signs of it.
    private func observe() {
        let nc = NotificationCenter.default
        var obs: [NSObjectProtocol] = []
        obs.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
            let e = n.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.fail("capture stopped (\(e?.localizedDescription ?? "runtime error"))")
        })
        obs.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
            self?.fail("capture was interrupted (another app took the device?)")
        })
        for d in [camera, mic].compactMap({ $0 }) {
            let name = d.localizedName
            obs.append(nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: d, queue: nil) { [weak self] _ in
                self?.fail("\(name) was disconnected")
            })
        }
        lock.lock(); observers = obs; lock.unlock()
    }

    private func fail(_ why: String) { _failure.mutate { if $0 == nil { $0 = why } } }

    public func setSinks(video: ((CVPixelBuffer, CMTime) -> Void)?, audio: ((CMSampleBuffer) -> Void)?) {
        lock.lock(); videoSink = video; audioSink = audio; lock.unlock()
    }

    private func toHost(_ t: CMTime) -> CMTime {
        guard let c = session.synchronizationClock, c !== HostClock.clock else { return t }
        return CMSyncConvertTime(t, from: c, to: HostClock.clock)
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOut {
            let size = sb.imageBuffer.map { (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) }
            _camera.mutate { s in
                s.framesDelivered += 1
                // The format chosen at setup is what was asked for; the frames are what the camera really sends (a
                // session preset or another app sharing the device can change it). The take's movie is sized from this.
                if let (w, h) = size, w > 0, h > 0, w != s.width || h != s.height { s.width = w; s.height = h }
            }
            if let pb = sb.imageBuffer { _latestFrame.mutate { $0 = pb } }
            let now = HostClock.now(), pts = toHost(sb.presentationTimeStamp)
            _activity.mutate { if $0.firstVideoAt == nil { $0.firstVideoAt = now }; $0.lastVideoAt = now; $0.lastVideoPTS = pts }
            lock.lock(); let sink = videoSink; lock.unlock()
            if let sink, let pb = sb.imageBuffer { sink(pb, pts) }
        } else {
            let now = HostClock.now()
            _activity.mutate { if $0.firstAudioAt == nil { $0.firstAudioAt = now }; $0.lastAudioAt = now }
            let host = toHost(sb.presentationTimeStamp)
            var input = sb
            if host != sb.presentationTimeStamp {
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: host, decodeTimeStamp: .invalid)
                var out: CMSampleBuffer?
                guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &out) == noErr,
                      let out else { return }
                input = out
            }
            guard let corrected = corrector?.process(input) else {
                if corrector?.unsupportedFormat == true { fail("delivers audio in a format that cannot be read") }
                return
            }
            let end = corrected.presentationTimeStamp + CMTime(value: CMTimeValue(CMSampleBufferGetNumSamples(corrected)), timescale: 48_000)
            lock.lock(); let sink = audioSink; lock.unlock()
            sink?(corrected)
            _activity.mutate { $0.lastAudioEnd = end }
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didDrop sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOut { _camera.mutate { $0.framesDroppedByCapture += 1 } }
    }
}
