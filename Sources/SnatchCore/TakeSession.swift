import CoreMedia
import Foundation

public struct TakeConfig: Sendable {
    public struct Video: Sendable {
        public var name: String
        public var source: SourceInfo
        public var codec: VideoCodec = .hevc
        public var bitrate = 60_000_000
        /// Displays: 30 fps by default. On an M1 Max, native 5K at 60 (or even 30) alongside a 4K HEVC camera
        /// overloads the encoder.
        public var fps: Int32 = 30
        /// Displays: exact output size; nil = native pixels scaled down to `maxLongEdge`.
        public var size: (width: Int, height: Int)?
        /// Displays: longest side when no exact size is set (nil = native). 3840 turns a 5120×3414 display into
        /// 3840×2560, which encoded cleanly in every test with the camera running.
        public var maxLongEdge: Int? = 3840
        public var tenBit = true
        /// Names of the audio outputs embedded as tracks in this movie, in order.
        public var audio: [String] = []
        public init(name: String, source: SourceInfo) { self.name = name; self.source = source }
    }
    public struct Audio: Sendable {
        public var name: String
        public var source: SourceInfo
        public init(name: String, source: SourceInfo) { self.name = name; self.source = source }
    }

    public var folder: URL
    public var videos: [Video] = []
    public var audios: [Audio] = []
    /// If a camera runs at an NTSC rate (29.97, 59.94…), pace screens at the matching NTSC rate, so every file
    /// in the take has one frame rate and a Resolve timeline never has to drop or repeat frames.
    public var screenMatchCameraRate = true
    /// Give up if a source hasn't delivered its first sample within this long.
    public var readyTimeoutSeconds = 5.0
    /// t0 is set this far in the future so every writer is open before the first sample that counts arrives.
    public var originLeadSeconds = 0.5
    public init(folder: URL) { self.folder = folder }
}

/// Written at start with status "recording" and rewritten at stop. A take left as "recording" was interrupted.
public struct TakeManifest: Codable, Sendable {
    public struct File: Codable, Sendable {
        public var name: String
        public var kind: String
        public var source: SourceInfo?
        public var embeddedAudio: [String] = []
        /// Imported from a camera that recorded on its own ("Insta360 Luna Ultra"); not recorded by this app.
        public var external: String?
        /// For external clips: seconds from the take's t0 to the clip's first frame.
        public var offset: Double?
        /// How `offset` was found: "audio" (matched to the take's mic) or "clock" (the cameras' clocks, ± seconds).
        public var syncMethod: String?
        /// "talking-head", "angle" or "b-roll".
        public var shot: String?

        public init(name: String, kind: String, source: SourceInfo? = nil, embeddedAudio: [String] = []) {
            self.name = name; self.kind = kind; self.source = source; self.embeddedAudio = embeddedAudio
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            kind = try c.decode(String.self, forKey: .kind)
            source = try c.decodeIfPresent(SourceInfo.self, forKey: .source)
            embeddedAudio = try c.decodeIfPresent([String].self, forKey: .embeddedAudio) ?? []
            external = try c.decodeIfPresent(String.self, forKey: .external)
            offset = try c.decodeIfPresent(Double.self, forKey: .offset)
            syncMethod = try c.decodeIfPresent(String.self, forKey: .syncMethod)
            shot = try c.decodeIfPresent(String.self, forKey: .shot)
        }
    }
    public var version = 1
    public var status: String
    public var startedAt: Date
    public var startTimecode: String
    public var originHostSeconds: Double
    public var durationSeconds: Double?
    public var files: [File]
    public var report: TakeReport?
    public var rating: TakeRating?
    public var note: String?
    /// The recording process, so recovery never touches a take that is still being recorded by a live process.
    public var pid: Int32?
    /// Moments flagged while recording (⌥⌘M, MCP add_marker), in seconds from t0.
    public var markers: [Marker]?
    public struct Marker: Codable, Sendable {
        public var seconds: Double
        public var label: String?
    }
}

public struct TakeReport: Codable, Sendable {
    public struct Video: Codable, Sendable {
        public var name: String
        public var kind: SourceKind
        public var screen: ScreenCaptureStats?
        public var camera: CameraStats?
        public var writer: VideoWriterStats?
    }
    public struct Audio: Codable, Sendable {
        public var name: String
        public var kind: SourceKind
        /// The device clock against the host clock, measured over the take.
        public var clock: AudioClockStats?
        /// The correction applied to keep it locked to video.
        public var driftCorrection: DriftStats?
        public var systemAudio: SystemAudioStats?
    }
    public var videos: [Video] = []
    public var audios: [Audio] = []
    public var problems: [String] = []
    public init() {}

    private enum K: String, CodingKey { case videos, audios, problems }
    public init(from decoder: Decoder) throws {
        // Takes recorded before multi-source reports still load (their per-source details are dropped).
        let c = try decoder.container(keyedBy: K.self)
        videos = try c.decodeIfPresent([Video].self, forKey: .videos) ?? []
        audios = try c.decodeIfPresent([Audio].self, forKey: .audios) ?? []
        problems = try c.decodeIfPresent([String].self, forKey: .problems) ?? []
    }
}

public final class TakeSession: @unchecked Sendable {
    public private(set) var config: TakeConfig
    /// Captures are running (monitoring or recording).
    public private(set) var capturing = false
    public var isRecording: Bool { origin != nil }

    private struct Screen { let name: String; let capture: ScreenCapture; let size: (Int, Int) }
    private var screens: [Screen] = []
    private var cameras: [String: DeviceCapture] = [:]
    private var mics: [String: DeviceCapture] = [:]
    private var tap: (name: String, tap: SystemAudioTap)?
    private var videoWriters: [String: VideoFileWriter] = [:]
    private var wavs: [String: WavWriter] = [:]
    private var manifest: TakeManifest?
    public private(set) var origin: TakeOrigin?
    /// True when screens are paced at fps·1000/1001 to match a camera.
    public private(set) var screenNTSC = false

    static func isNTSC(_ fps: Double) -> Bool {
        let n = (fps * 1.001).rounded()
        return abs(fps - n / 1.001) < 0.005 && abs(fps - fps.rounded()) > 0.01
    }
    private let monitor = HealthMonitor()
    /// Every distinct warning shown during the take, kept for the report.
    private let seenWarnings = Locked<[String]>([])

    public init(config: TakeConfig) { self.config = config }

    private var power: PowerAssertion?

    /// Opens every source and starts recording: `startCaptures()` then `beginTake()`.
    public func start(lead: Double? = nil) async throws {
        try await startCaptures()
        try await beginTake(lead: lead)
    }

    /// Opens and runs every source without writing anything: monitoring (previews, meters). `beginTake()` then
    /// starts writing with no gap, since the devices are already running.
    public func startCaptures() async throws {
        guard !capturing else { return }
        do { try await openCaptures() } catch {
            // Never leave half the sources running (camera light on, mic open) after a failed start.
            await closeCaptures(at: HostClock.now())
            throw error
        }
        capturing = true
    }

    private func closeCaptures(at end: CMTime) async {
        for s in screens { await s.capture.stop(at: end) }
        for d in cameras.values { d.stop() }
        for d in mics.values { d.stop() }
        tap?.tap.stop()
    }

    private func openCaptures() async throws {
        if config.videos.contains(where: { $0.source.kind == .display }) { await PowerAssertion.wakeDisplays() }

        // 1. Start every capture (pre-roll). Nothing is written yet. Devices first: the camera's rate decides
        //    whether screens run at an NTSC rate.
        for v in config.videos where v.source.kind == .camera {
            let d = try DeviceCapture(cameraID: v.source.id, micID: nil)
            d.start()
            cameras[v.name] = d
        }
        for a in config.audios where a.source.kind == .microphone {
            let d = try DeviceCapture(cameraID: nil, micID: a.source.id)
            d.start()
            mics[a.name] = d
        }
        let firstCamera = config.videos.first { $0.source.kind == .camera }.flatMap { cameras[$0.name] }
        screenNTSC = config.screenMatchCameraRate && firstCamera.map { Self.isNTSC($0.cameraStats.fps) } == true
        for v in config.videos where v.source.kind == .display {
            guard let id = CGDirectDisplayID(v.source.id) else { throw SnatchError.notFound("display id \(v.source.id)") }
            let mode = CGDisplayCopyDisplayMode(id)
            let nw = mode?.pixelWidth ?? 1920, nh = mode?.pixelHeight ?? 1080
            var (w, h) = v.size ?? (nw, nh)
            if v.size == nil, let maxEdge = v.maxLongEdge, max(nw, nh) > maxEdge {
                let scale = Double(maxEdge) / Double(max(nw, nh))
                // Even dimensions, as HEVC 4:2:0 requires.
                w = Int((Double(nw) * scale / 2).rounded()) * 2
                h = Int((Double(nh) * scale / 2).rounded()) * 2
            }
            let s = ScreenCapture(displayID: id, width: w, height: h, fps: v.fps, ntsc: screenNTSC, tenBit: v.tenBit)
            screens.append(Screen(name: v.name, capture: s, size: (w, h)))
            try await s.start()
        }
        if let a = config.audios.first(where: { $0.source.kind == .systemAudio }) {
            let t = SystemAudioTap()
            tap = (a.name, t)
            try t.start()
        }
        try await waitUntilAllDelivering()
    }

    /// Stops monitoring without recording.
    public func stopCaptures() async {
        guard capturing, origin == nil else { return }
        await closeCaptures(at: HostClock.now())
        capturing = false
    }

    private func channels(ofAudio name: String) -> Int {
        if let m = mics[name] { return m.micChannels }
        if let t = tap, t.name == name { return t.tap.channels }
        return 2
    }

    private var timecodeFPS: Int { Int(config.videos.first { $0.source.kind == .display }?.fps ?? 30) }

    /// Starts writing the take (into `folder`, or the configured folder). Captures must be running.
    /// When frame zero of the current take is (wall clock), once a take has begun.
    public var originWall: Date? { origin?.wall }
    /// Mics that have peaked above −40 dBFS during this take (health() only runs on one thread at a time).
    private var heardMics: Set<String> = []

    public func beginTake(folder: URL? = nil, lead: Double? = nil) async throws {
        guard capturing else { throw SnatchError.capture("captures are not running") }
        guard origin == nil else { throw SnatchError.capture("already recording") }
        if let folder { config.folder = folder }
        heardMics = []
        try FileManager.default.createDirectory(at: config.folder, withIntermediateDirectories: true)
        power = PowerAssertion(reason: "Recording a take")
        _ = health()  // reset rate counters

        // 2. Pick the take origin slightly in the future, then open every file against it.
        //    Samples before t0 are trimmed by the writers; nothing after t0 can arrive before its writer exists.
        let lead = lead ?? config.originLeadSeconds
        let origin = TakeOrigin(host: HostClock.now() + CMTime(seconds: lead, preferredTimescale: 1_000_000_000), wall: Date().addingTimeInterval(lead))
        self.origin = origin
        var files: [TakeManifest.File] = []

        for v in config.videos {
            let tracks = v.audio.map { (name: $0, channels: channels(ofAudio: $0)) }
            let url = config.folder.appendingPathComponent("\(v.name).mov")
            var spec: VideoSpec
            if let cam = cameras[v.name] {
                let st = cam.cameraStats
                spec = VideoSpec(width: st.width, height: st.height, fps: st.fps, bitrate: v.bitrate, tenBit: false)
            } else if let s = screens.first(where: { $0.name == v.name }) {
                spec = VideoSpec(width: s.size.0, height: s.size.1, fps: screenNTSC ? Double(v.fps) * 1000 / 1001 : Double(v.fps),
                                 bitrate: v.bitrate, tenBit: v.tenBit)
            } else { continue }
            spec.codec = v.codec
            let w = try VideoFileWriter(url: url, spec: spec, audioTracks: tracks, origin: origin)
            videoWriters[v.name] = w
            files.append(.init(name: url.lastPathComponent, kind: "video", source: v.source, embeddedAudio: v.audio))
        }
        for a in config.audios {
            let url = config.folder.appendingPathComponent("\(a.name).wav")
            wavs[a.name] = WavWriter(url: url, origin: origin)
            files.append(.init(name: url.lastPathComponent, kind: "audio", source: a.source))
        }

        // 3. Route samples. Video goes to its movie; audio fans out to its WAV and to every movie that embeds it.
        for s in screens { if let w = videoWriters[s.name] { s.capture.attach(w, origin: origin) } }
        for (name, cam) in cameras {
            guard let w = videoWriters[name] else { continue }
            cam.setSinks(video: { pb, pts in w.appendVideo(pb, at: pts) }, audio: nil)
        }
        func audioSink(_ name: String) -> (CMSampleBuffer) -> Void {
            let wav = wavs[name]
            let movies = config.videos.filter { $0.audio.contains(name) }.compactMap { videoWriters[$0.name] }
            return { sb in
                wav?.append(sb)
                for m in movies { m.appendAudio(sb, track: name) }
            }
        }
        for (name, mic) in mics { mic.setSinks(video: nil, audio: audioSink(name)) }
        if let t = tap { t.tap.attach(audioSink(t.name), origin: origin.host) }

        if HostClock.now() > origin.host {
            throw SnatchError.capture("opening files took longer than \(lead)s; samples at the start would be lost")
        }

        manifest = TakeManifest(status: "recording", startedAt: origin.wall, startTimecode: origin.timecodeString(fps: timecodeFPS),
                                originHostSeconds: origin.host.seconds, files: files)
        manifest?.pid = getpid()
        try writeManifest()
        _ = health()  // baseline, so the first real reading doesn't count pre-roll frames
    }

    public func stop() async throws -> TakeReport {
        guard let origin else { throw SnatchError.capture("not recording") }
        let end = HostClock.now()
        var report = TakeReport()

        for s in screens { await s.capture.stop(at: end) }
        capturing = false
        for d in cameras.values { d.stop() }
        for d in mics.values { d.stop() }
        tap?.tap.finish(at: end)
        tap?.tap.stop()

        for v in config.videos {
            var r = TakeReport.Video(name: v.name, kind: v.source.kind)
            r.screen = screens.first { $0.name == v.name }?.capture.stats
            r.camera = cameras[v.name]?.cameraStats
            if let w = videoWriters[v.name] { r.writer = try await w.finish(at: end) }
            report.videos.append(r)
            if let s = r.screen, s.copyPoolExhausted > 0 { report.problems.append("\(v.name): copy pool full \(s.copyPoolExhausted)× (encoder falling behind)") }
            if let s = r.screen, s.slotsMissed > 0 { report.problems.append("\(v.name): \(s.slotsMissed) slots had no frame") }
            if let c = r.camera, c.framesDroppedByCapture > 0 { report.problems.append("\(v.name): capture dropped \(c.framesDroppedByCapture) frames") }
            if let w = r.writer {
                if w.framesDroppedAtWriter > 0 { report.problems.append("\(v.name): encoder dropped \(w.framesDroppedAtWriter) frames") }
                for (t, n) in w.audioBuffersDropped where n > 0 { report.problems.append("\(v.name): audio \(t): \(n) buffers dropped at writer") }
            }
        }
        for a in config.audios {
            var r = TakeReport.Audio(name: a.name, kind: a.source.kind)
            if let m = mics[a.name] { r.driftCorrection = m.micDrift }
            if let t = tap, t.name == a.name { r.driftCorrection = t.tap.drift; r.systemAudio = t.tap.stats }
            if let d = r.driftCorrection, d.discontinuities > 0, a.source.kind == .microphone {
                report.problems.append("\(a.name): \(d.discontinuities) discontinuities (\(d.insertedFrames) frames of silence inserted, \(d.droppedFrames) dropped)")
            }
            if let w = wavs[a.name] {
                let ms = Double(w.paddedFrames) / 48.0
                if ms > 10, a.source.kind == .microphone { report.problems.append("\(a.name).wav: first sample arrived \(Int(ms)) ms after t0 (padded with silence)") }
                if w.gapFrames > 0, a.source.kind == .microphone { report.problems.append("\(a.name).wav: \(w.gapFrames) frames of silence filled into gaps") }
                r.clock = w.finish(at: end)
            }
            report.audios.append(r)
        }

        report.problems += seenWarnings.value
        manifest?.status = "complete"
        manifest?.durationSeconds = (end - origin.host).seconds
        manifest?.report = report
        try writeManifest()
        power?.release(); power = nil
        return report
    }

    /// Flags this moment of the running take. Saved to take.json at once (survives a crash).
    @discardableResult
    public func addMarker(_ label: String? = nil) throws -> TakeManifest.Marker {
        guard let origin else { throw SnatchError.capture("not recording") }
        let m = TakeManifest.Marker(seconds: max(0, (HostClock.now() - origin.host).seconds), label: label)
        let existing = manifest?.markers ?? []
        manifest?.markers = existing + [m]
        try writeManifest()
        return m
    }

    /// Audio peaks (dBFS, max over channels) since the last call, by output name: for fast UI meters.
    public func meterPeaks() -> [String: Double] {
        var out: [String: Double] = [:]
        for (name, m) in mics { if let p = m.takeMicMeter() { out[name] = p.max() ?? -120 } }
        if let t = tap, let p = t.tap.takeMeter() { out[t.name] = p.max() ?? -120 }
        return out
    }

    /// Latest frame of a video output (display or camera), while capturing. For previews.
    public func latestFrame(_ name: String) -> CVPixelBuffer? {
        if let c = cameras[name] { return c.latestCameraFrame }
        return screens.first { $0.name == name }?.capture.latestFrame
    }

    /// Latest frame of the first output of a kind (for "screen"/"camera" shorthands).
    public func latestFrame(kind: SourceKind) -> CVPixelBuffer? {
        config.videos.first { $0.source.kind == kind }.flatMap { latestFrame($0.name) }
    }

    /// Rates and warnings since the previous call. Call about once a second while recording.
    public func health() -> TakeHealth {
        let now = HostClock.now()
        let elapsed = origin.map { max(0, (now - $0.host).seconds) } ?? 0
        let dt = monitor.interval(now: now.seconds, notBefore: origin?.host.seconds)
        var h = TakeHealth(elapsedSeconds: elapsed)
        let m = monitor

        func video(_ name: String, delivered: Int, writer: VideoFileWriter?, fps: Double, captureDropped: Int = 0) {
            guard let writer else { return }
            let w = writer.stats
            let v = TakeHealth.Video(
                name: name,
                deliveredFPS: Double(m.delta("\(name).delivered", delivered)) / dt,
                writtenFPS: Double(m.delta("\(name).written", w.framesWritten)) / dt,
                encoderBacklog: writer.backlog,
                encoderStalls: m.delta("\(name).stalls", w.encoderStalls),
                longestStallMs: w.longestStallMs,
                dropped: w.framesDroppedAtWriter + captureDropped)
            h.video.append(v)
            if m.sustained("\(name).backlog", Double(v.encoderBacklog) > fps / 2) {
                h.warnings.append("\(name): encoder is falling behind (\(v.encoderBacklog) frames queued). Lower resolution, fps or bitrate.")
            }
            if m.delta("\(name).dropped", v.dropped) > 0 { h.warnings.append("\(name): \(v.dropped) frames dropped") }
        }
        for v in config.videos {
            if let s = screens.first(where: { $0.name == v.name }) {
                let st = s.capture.stats
                video(v.name, delivered: st.framesDelivered, writer: videoWriters[v.name], fps: Double(v.fps))
                if m.delta("\(v.name).pool", st.copyPoolExhausted) > 0 {
                    h.warnings.append("\(v.name): encoder stalled long enough to exhaust the frame buffer; motion may stutter")
                }
            } else if let c = cameras[v.name] {
                let st = c.cameraStats
                video(v.name, delivered: st.framesDelivered, writer: videoWriters[v.name], fps: st.fps, captureDropped: st.framesDroppedByCapture)
            }
        }

        func audio(_ name: String, levels: AudioLevels?, drift: DriftStats?, isMic: Bool) {
            guard let levels else { return }
            let a = TakeHealth.Audio(name: name, peakDBFS: levels.peakDBFS, clippedSamples: levels.clippedSamples,
                                     devicePPM: drift?.devicePPM ?? 0, discontinuities: drift?.discontinuities ?? 0)
            h.audio.append(a)
            if a.clippedSamples > 0 { h.warnings.append("\(name): clipping. Turn the gain down.") }
            guard isMic else { return }
            if let d = drift, m.delta("\(name).disc", d.discontinuities) > 0 {
                h.warnings.append("\(name): audio dropped out (device glitch); the gap was filled with silence")
            }
            // Quiet stretches are normal; a mic that hasn't picked up anything voice-loud 10 s into the take is not.
            if (a.peakDBFS.max() ?? -120) > -40 { heardMics.insert(name) }
            if !heardMics.contains(name), h.elapsedSeconds >= 10 {
                h.warnings.append("\(name): hasn't heard anything since the take started. Wrong mic, muted, or gain down?")
            }
        }
        for a in config.audios {
            if let mic = mics[a.name] { audio(a.name, levels: mic.takeMicLevels(), drift: mic.micDrift, isMic: true) }
            else if let t = tap, t.name == a.name { audio(a.name, levels: t.tap.takeLevels(), drift: nil, isMic: false) }
        }

        let bytes = HealthMonitor.folderBytes(config.folder)
        let estimate = Double(config.videos.map(\.bitrate).reduce(0, +)) / 8 + Double(config.audios.count + config.videos.map(\.audio.count).reduce(0, +)) * 48_000 * 2 * 3
        h.dataRateMBps = (elapsed > 10 ? Double(bytes) / elapsed : estimate) / 1_000_000
        h.diskFreeBytes = HealthMonitor.diskFree(config.folder)
        if let free = h.diskFreeBytes, h.dataRateMBps > 0 {
            let minutes = Double(free) / (h.dataRateMBps * 1_000_000) / 60
            h.diskMinutesLeft = minutes
            if minutes < 15 { h.warnings.append("Disk: only \(Int(minutes)) minutes of recording left") }
        }
        let stamp = String(format: "%d:%02d", Int(elapsed) / 60, Int(elapsed) % 60)
        seenWarnings.mutate { seen in
            for w in h.warnings where !seen.contains(where: { $0.hasSuffix(w) }) { seen.append("at \(stamp): \(w)") }
        }
        return h
    }

    /// Pre-roll: wait until every source is actually producing samples (system audio taps can take ~2.5 s).
    private func waitUntilAllDelivering() async throws {
        let deadline = Date().addingTimeInterval(config.readyTimeoutSeconds)
        while true {
            var waiting: [String] = []
            for s in screens where s.capture.firstFrameAt == nil { waiting.append(s.name) }
            for (name, c) in cameras where c.firstVideoAt == nil { waiting.append(name) }
            for (name, m) in mics where m.firstAudioAt == nil { waiting.append(name) }
            // System audio is not awaited: the tap only delivers while something plays; silence is generated instead.
            if waiting.isEmpty { return }
            if Date() > deadline {
                var hint = ""
                if waiting.contains(where: { cameras[$0] != nil }) {
                    hint = ". A camera that sends nothing is usually in use by another app, a virtual camera whose app isn't running, or a built-in camera with the lid closed"
                }
                throw SnatchError.capture("no samples from \(waiting.sorted().joined(separator: ", ")) after \(config.readyTimeoutSeconds)s\(hint)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func writeManifest() throws {
        try manifest?.save(to: config.folder)
    }
}
