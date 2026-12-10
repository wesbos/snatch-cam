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

    /// Which device each output is using. Two configs of one scene differ in this when a device came or went.
    public var sourceKey: String {
        (videos.map { "\($0.name)=\($0.source.id)" } + audios.map { "\($0.name)=\($0.source.id)" }).joined(separator: "\n")
    }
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
        /// For external clips synced by audio: how fast the clip's clock ran against the take's, in parts per million
        /// (measured at both ends of the overlap). `offset` holds at the start; it is out by `driftPPM` µs per second later.
        public var driftPPM: Double?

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
            driftPPM = try c.decodeIfPresent(Double.self, forKey: .driftPPM)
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
        /// The written (drift-corrected) stream against the host clock: about 0 ppm when the correction worked.
        /// The device's own clock is `driftCorrection.devicePPM`.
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

/// One set of running captures, and at most one take written from them.
///
/// Thread safety: the UI ticker, MCP calls and the lifecycle (start, stop) all touch a session at once. `lock` guards
/// every stored property; lifecycle steps are serialised by `phase`, which is checked and advanced under the lock
/// before the first `await`, so two starts or two stops cannot both proceed.
public final class TakeSession: @unchecked Sendable {
    private enum Phase { case idle, opening, monitoring, beginning, recording, stopping }
    private struct Screen { let name: String; let capture: ScreenCapture; let size: (Int, Int) }
    private struct Captures {
        var screens: [Screen] = []
        var cameras: [String: DeviceCapture] = [:]
        var mics: [String: DeviceCapture] = [:]
        var tap: (name: String, tap: SystemAudioTap)?
    }
    private struct Writers {
        var video: [String: VideoFileWriter] = [:]
        var wavs: [String: WavWriter] = [:]
    }
    /// Counters as they stood at frame zero. The captures usually ran (monitoring) long before the take, and their
    /// counters are cumulative: the take's report is the difference.
    private struct Baseline {
        var screens: [String: ScreenCaptureStats] = [:]
        var cameras: [String: CameraStats] = [:]
        var drift: [String: DriftStats] = [:]
        var tap = SystemAudioStats()
    }

    private let lock = NSLock()
    private var phase = Phase.idle
    private var _config: TakeConfig
    private var cap = Captures()
    private var out = Writers()
    private var manifest: TakeManifest?
    private var _origin: TakeOrigin?
    private var _screenNTSC = false
    private var baseline = Baseline()
    /// Bumped for each take, so a baseline scheduled for an abandoned take does nothing.
    private var takeID = 0
    /// Reads health once a second from frame zero to stop (`lock`). Warnings are only recorded when health is read,
    /// so without it a stall that recovered before the stop went unreported in a take nobody polled (MCP, scripts).
    private var watchdog: DispatchSourceTimer?
    private var power: PowerAssertion?

    public var config: TakeConfig { lock.withLock { _config } }
    /// Captures are running (monitoring or recording).
    public var capturing: Bool { lock.withLock { phase == .monitoring || phase == .beginning || phase == .recording } }
    public var isRecording: Bool { origin != nil }
    public var origin: TakeOrigin? { lock.withLock { _origin } }
    /// True when screens are paced at fps·1000/1001 to match a camera.
    public var screenNTSC: Bool { lock.withLock { _screenNTSC } }
    /// When frame zero of the current take is (wall clock), once a take has begun.
    public var originWall: Date? { origin?.wall }

    static func isNTSC(_ fps: Double) -> Bool {
        let n = (fps * 1.001).rounded()
        return abs(fps - n / 1.001) < 0.005 && abs(fps - fps.rounded()) > 0.01
    }

    private let monitor = HealthMonitor()
    /// Serialises health readings: the monitor's baselines and `heardMics` are only touched while holding it.
    private let healthLock = NSLock()
    private var lastHealth: (at: Double, value: TakeHealth)?
    /// Every distinct warning raised during the take, kept for the report. Keyed, so a message whose number changes
    /// ("12 frames queued", "13 frames queued") is one entry, not one a second.
    private let seenWarnings = Locked<[(key: String, text: String)]>([])
    /// Mics that have peaked above −40 dBFS during this take.
    private var heardMics: Set<String> = []

    public init(config: TakeConfig) { _config = config }

    private func move(from: Set<Phase>, to: Phase) -> Bool {
        lock.withLock {
            guard from.contains(phase) else { return false }
            phase = to
            return true
        }
    }

    /// Opens every source and starts recording: `startCaptures()` then `beginTake()`.
    public func start(lead: Double? = nil) async throws {
        try await startCaptures()
        do { try await beginTake(lead: lead) } catch {
            // This call opened the captures, so it closes them: nothing stays running after a failed start.
            await stopCaptures()
            throw error
        }
    }

    /// Opens and runs every source without writing anything: monitoring (previews, meters). `beginTake()` then
    /// starts writing with no gap, since the devices are already running.
    public func startCaptures() async throws {
        if capturing { return }
        guard move(from: [.idle], to: .opening) else { throw SnatchError.capture("the captures are busy") }
        var c = Captures()
        var ntsc = false
        do { try await openCaptures(&c, ntsc: &ntsc) } catch {
            // Never leave half the sources running (camera light on, mic open) after a failed start.
            await closeCaptures(c, at: HostClock.now())
            lock.withLock { phase = .idle }
            throw error
        }
        lock.withLock { cap = c; _screenNTSC = ntsc; phase = .monitoring }
    }

    private func closeCaptures(_ c: Captures, at end: CMTime) async {
        for s in c.screens { await s.capture.stop(at: end) }
        for d in c.cameras.values { d.stop() }
        for d in c.mics.values { d.stop() }
        c.tap?.tap.stop()
    }

    private func openCaptures(_ c: inout Captures, ntsc: inout Bool) async throws {
        let config = self.config
        if config.videos.contains(where: { $0.source.kind == .display }) { await PowerAssertion.wakeDisplays() }

        // 1. Start every capture (pre-roll). Nothing is written yet. Devices first: the camera's rate decides
        //    whether screens run at an NTSC rate.
        for v in config.videos where v.source.kind == .camera {
            let d = try DeviceCapture(cameraID: v.source.id, micID: nil)
            c.cameras[v.name] = d
            d.start()
        }
        for a in config.audios where a.source.kind == .microphone {
            let d = try DeviceCapture(cameraID: nil, micID: a.source.id)
            c.mics[a.name] = d
            d.start()
        }
        let firstCamera = config.videos.first { $0.source.kind == .camera }.flatMap { c.cameras[$0.name] }
        ntsc = config.screenMatchCameraRate && firstCamera.map { Self.isNTSC($0.cameraStats.fps) } == true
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
            let s = ScreenCapture(displayID: id, width: w, height: h, fps: v.fps, ntsc: ntsc, tenBit: v.tenBit)
            c.screens.append(Screen(name: v.name, capture: s, size: (w, h)))
            try await s.start()
        }
        if let a = config.audios.first(where: { $0.source.kind == .systemAudio }) {
            let t = SystemAudioTap()
            c.tap = (a.name, t)
            try t.start()
        }
        try await waitUntilAllDelivering(c, timeout: config.readyTimeoutSeconds)
    }

    /// Stops monitoring without recording.
    public func stopCaptures() async {
        guard let c = lock.withLock({ () -> Captures? in
            guard phase == .monitoring else { return nil }
            phase = .opening   // nobody else may start or stop while the devices close
            let c = cap; cap = Captures()
            return c
        }) else { return }
        await closeCaptures(c, at: HostClock.now())
        lock.withLock { phase = .idle }
    }

    /// Sources that are not delivering right now: stopped with an error, or silent for over a second. A take begun
    /// on them would be missing a file, or hold a frozen picture.
    public func staleSources() -> [String] {
        let c = lock.withLock { cap }
        let now = HostClock.now()
        func old(_ t: CMTime?) -> Bool { t.map { (now - $0).seconds > 1 } ?? true }
        var stale: [String] = []
        for s in c.screens where s.capture.failure != nil { stale.append(s.name) }
        for (name, d) in c.cameras where d.failure != nil || old(d.activity.lastVideoAt) { stale.append(name) }
        for (name, d) in c.mics where d.failure != nil || old(d.activity.lastAudioAt) { stale.append(name) }
        if let t = c.tap, t.tap.failure != nil { stale.append(t.name) }
        return stale.sorted()
    }

    private struct LeadExceeded: Error { let lead: Double }

    /// Starts writing the take (into `folder`, or the configured folder). Captures must be running. If this
    /// throws, nothing of the take is left behind and the captures keep running as before (monitoring).
    public func beginTake(folder: URL? = nil, lead: Double? = nil) async throws {
        guard move(from: [.monitoring], to: .beginning) else {
            throw SnatchError.capture(isRecording ? "already recording" : "captures are not running")
        }
        do {
            let stale = staleSources()
            guard stale.isEmpty else { throw SnatchError.capture("\(stale.joined(separator: ", ")) stopped delivering (unplugged, asleep or taken by another app?)") }
            if let folder { lock.withLock { _config.folder = folder } }
            do { try openTake(lead: lead ?? config.originLeadSeconds) } catch let e as LeadExceeded {
                // The default lead was too short for this machine right now (encoders opening cold, under load). The
                // second go is quicker (they are warm) and gets three times as long. A countdown is the user's choice.
                guard lead == nil else { throw SnatchError.capture("opening files took longer than \(e.lead)s; samples at the start would be lost") }
                let longer = max(1.5, e.lead * 3)
                do { try openTake(lead: longer) } catch is LeadExceeded {
                    throw SnatchError.capture("opening files took longer than \(longer)s; samples at the start would be lost")
                }
            }
            lock.withLock { phase = .recording }
        } catch {
            lock.withLock { phase = .monitoring }
            throw error
        }
    }

    /// Opens every file against a new origin and routes samples to them. On a throw, everything it made is undone.
    private func openTake(lead: Double) throws {
        let (config, c) = lock.withLock { (_config, cap) }
        try FileManager.default.createDirectory(at: config.folder, withIntermediateDirectories: true)
        let power = PowerAssertion(reason: "Recording a take")

        // 2. Pick the take origin slightly in the future, then open every file against it.
        //    Samples before t0 are trimmed by the writers; nothing after t0 can arrive before its writer exists.
        let origin = TakeOrigin(host: HostClock.now() + CMTime(seconds: lead, preferredTimescale: 1_000_000_000), wall: Date().addingTimeInterval(lead))
        var w = Writers()
        var files: [TakeManifest.File] = []
        do {
            func channels(_ name: String) -> Int {
                if let m = c.mics[name] { return m.micChannels }
                if let t = c.tap, t.name == name { return t.tap.channels }
                return 2
            }
            var specs: [(TakeConfig.Video, VideoSpec)] = []
            for v in config.videos {
                var spec: VideoSpec
                if let cam = c.cameras[v.name] {
                    let st = cam.cameraStats
                    spec = VideoSpec(width: st.width, height: st.height, fps: st.fps, bitrate: v.bitrate, tenBit: false)
                } else if let s = c.screens.first(where: { $0.name == v.name }) {
                    spec = VideoSpec(width: s.size.0, height: s.size.1, fps: screenNTSC ? Double(v.fps) * 1000 / 1001 : Double(v.fps),
                                     bitrate: v.bitrate, tenBit: s.capture.tenBit)
                } else { continue }
                spec.codec = v.codec
                specs.append((v, spec))
            }
            // One timecode rate for the take: the WAVs' time reference is cut to the same frame as the movies' label.
            let rate = specs.first?.1.fps ?? 30
            for (v, spec) in specs {
                let url = config.folder.appendingPathComponent("\(v.name).mov")
                w.video[v.name] = try VideoFileWriter(url: url, spec: spec, audioTracks: v.audio.map { (name: $0, channels: channels($0)) }, origin: origin)
                files.append(.init(name: url.lastPathComponent, kind: "video", source: v.source, embeddedAudio: v.audio))
            }
            for a in config.audios {
                let url = config.folder.appendingPathComponent("\(a.name).wav")
                w.wavs[a.name] = WavWriter(url: url, origin: origin, timeReferenceSeconds: origin.timeReferenceSeconds(rate: rate))
                files.append(.init(name: url.lastPathComponent, kind: "audio", source: a.source))
            }

            var m = TakeManifest(status: "recording", startedAt: origin.wall, startTimecode: origin.timecodeString(rate: rate),
                                 originHostSeconds: origin.host.seconds, files: files)
            m.pid = getpid()
            let id = lock.withLock { () -> Int in
                out = w; _origin = origin; manifest = m; self.power = power
                takeID += 1
                return takeID
            }
            seenWarnings.mutate { $0 = [] }
            healthLock.withLock { heardMics = []; monitor.reset(); lastHealth = nil; _ = computeHealth() }
            snapshotBaseline()

            // 3. Route samples. Video goes to its movie; audio fans out to its WAV and to every movie that embeds it.
            for s in c.screens { if let vw = w.video[s.name] { s.capture.attach(vw, origin: origin) } }
            for (name, cam) in c.cameras {
                guard let vw = w.video[name] else { continue }
                cam.setSinks(video: { pb, pts in vw.appendVideo(pb, at: pts) }, audio: nil)
            }
            func audioSink(_ name: String) -> (CMSampleBuffer) -> Void {
                let wav = w.wavs[name]
                let movies = config.videos.filter { $0.audio.contains(name) }.compactMap { w.video[$0.name] }
                return { sb in
                    wav?.append(sb)
                    for m in movies { m.appendAudio(sb, track: name) }
                }
            }
            for (name, mic) in c.mics { mic.setSinks(video: nil, audio: audioSink(name)) }
            if let t = c.tap { t.tap.attach(audioSink(t.name), origin: origin.host) }

            if HostClock.now() > origin.host { throw LeadExceeded(lead: lead) }
            try m.save(to: config.folder)

            // The report counts from frame zero, not from now: a clap during the countdown is not the take's problem.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, (origin.host - HostClock.now()).seconds)) { [weak self] in
                guard let self, self.lock.withLock({ self.takeID == id && self._origin != nil }) else { return }
                self.snapshotBaseline()
                self.seenWarnings.mutate { $0 = [] }
                let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
                t.setEventHandler { [weak self] in
                    guard let self, self.lock.withLock({ self.takeID == id && self._origin != nil }) else { return }
                    _ = self.health()
                }
                self.lock.withLock { self.watchdog?.cancel(); self.watchdog = t }
                t.resume()
            }
        } catch {
            discardTake(c, w, folder: config.folder)
            power.release()
            throw error
        }
    }

    /// Undoes a take that never started: sinks off, files gone, back to monitoring. The captures stay open.
    private func discardTake(_ c: Captures, _ w: Writers, folder: URL) {
        lock.withLock { watchdog?.cancel(); watchdog = nil }
        for s in c.screens { s.capture.detach() }
        for d in c.cameras.values { d.setSinks(video: nil, audio: nil) }
        for d in c.mics.values { d.setSinks(video: nil, audio: nil) }
        c.tap?.tap.detach()
        for v in w.video.values { v.cancel() }
        for a in w.wavs.values { a.cancel() }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("take.json"))
        // The folder too, if this take made it and nothing else is in it.
        if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? FileManager.default.removeItem(at: folder) }
        lock.withLock { out = Writers(); _origin = nil; manifest = nil; power = nil }
    }

    private func snapshotBaseline() {
        let c = lock.withLock { cap }
        var b = Baseline()
        for s in c.screens { b.screens[s.name] = s.capture.stats }
        for (n, d) in c.cameras { b.cameras[n] = d.cameraStats }
        for (n, d) in c.mics { b.drift[n] = d.micDrift }
        if let t = c.tap { b.tap = t.tap.stats; b.drift[t.name] = t.tap.drift }
        lock.withLock { baseline = b }
    }

    /// Keeps the sinks attached a little past `end`, until what was captured before `end` has been delivered.
    /// Capture is a few buffers behind real time; cutting at once loses the tail (the WAV would end in silence).
    private func drainTail(_ c: Captures, _ w: Writers, until end: CMTime) async {
        let started = Date()
        while Date().timeIntervalSince(started) < 0.4 {
            let now = HostClock.now()
            func live(_ t: CMTime?) -> Bool { t.map { (now - $0).seconds < 0.5 } ?? false }
            var waiting = false
            for (name, cam) in c.cameras where w.video[name] != nil && cam.failure == nil {
                let a = cam.activity
                let frame = CMTime(seconds: 1 / max(1, cam.cameraStats.fps), preferredTimescale: 1_000_000)
                if live(a.lastVideoAt), let pts = a.lastVideoPTS, pts < end - frame { waiting = true }
            }
            for (_, mic) in c.mics where mic.failure == nil {
                let a = mic.activity
                if live(a.lastAudioAt), let e = a.lastAudioEnd, e < end { waiting = true }
            }
            // The tap's generated silence runs 150 ms behind real time: give it that, no more.
            if let t = c.tap, t.tap.failure == nil, Date().timeIntervalSince(started) < 0.25, let e = t.tap.timelineEnd, e < end { waiting = true }
            if !waiting { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    public func stop() async throws -> TakeReport {
        guard let (origin, c, w, config, base) = lock.withLock({ () -> (TakeOrigin, Captures, Writers, TakeConfig, Baseline)? in
            guard phase == .recording, let o = _origin else { return nil }
            phase = .stopping
            return (o, cap, out, _config, baseline)
        }) else { throw SnatchError.capture("not recording") }
        let end = HostClock.now()
        var report = TakeReport()

        // Stopped during the countdown: nothing was recorded. Leave no take behind rather than an empty "complete" one.
        if end <= origin.host {
            discardTake(c, w, folder: config.folder)
            await closeCaptures(c, at: end)
            lock.withLock { cap = Captures(); phase = .idle }
            throw SnatchError.cancelled("stopped before frame zero; nothing was recorded")
        }
        let duration = (end - origin.host).seconds

        lock.withLock { watchdog?.cancel(); watchdog = nil }
        // A last reading, so problems still active at the stop are in the report.
        healthLock.withLock { _ = computeHealth() }

        for s in c.screens { await s.capture.stop(at: end) }
        await drainTail(c, w, until: end)
        for d in c.cameras.values { d.stop() }
        for d in c.mics.values { d.stop() }
        c.tap?.tap.finish(at: end)
        c.tap?.tap.stop()

        func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
        var missing: Set<String> = []
        // Every file is finished whatever happens to the others: one failed movie must not leave the rest unplayable.
        for v in config.videos {
            var r = TakeReport.Video(name: v.name, kind: v.source.kind)
            if var s = c.screens.first(where: { $0.name == v.name })?.capture.stats {
                let b = base.screens[v.name] ?? ScreenCaptureStats()
                s.framesDelivered -= b.framesDelivered; s.copyPoolExhausted -= b.copyPoolExhausted
                r.screen = s
            }
            if var cs = c.cameras[v.name]?.cameraStats {
                let b = base.cameras[v.name] ?? CameraStats()
                cs.framesDelivered -= b.framesDelivered; cs.framesDroppedByCapture -= b.framesDroppedByCapture
                r.camera = cs
            }
            if let vw = w.video[v.name] {
                do { r.writer = try await vw.finish(at: end) } catch {
                    r.writer = vw.stats
                    report.problems.append("\(v.name).mov: could not be finished (\(error))")
                }
            }
            report.videos.append(r)
            if let s = r.screen, s.copyPoolExhausted > 0 { report.problems.append("\(v.name): copy pool full \(s.copyPoolExhausted)× (encoder falling behind)") }
            if let s = r.screen, s.slotsMissed > 0 { report.problems.append("\(v.name): \(s.slotsMissed) slots had no frame") }
            if let cs = r.camera, cs.framesDroppedByCapture > 0 { report.problems.append("\(v.name): capture dropped \(cs.framesDroppedByCapture) frames") }
            if let ws = r.writer {
                if let why = ws.failure {
                    report.problems.append("\(v.name).mov: stopped being written at \(clock(ws.failedAtSeconds ?? ws.lastPTSSeconds)) (\(why)); \(ws.framesLostAfterFailure) later frames are lost")
                } else if duration - ws.lastPTSSeconds > 1 {
                    report.problems.append(String(format: "%@.mov: the picture ends at %@ of a %@ take (the source stopped delivering)", v.name, clock(ws.lastPTSSeconds), clock(duration)))
                }
                if ws.framesDroppedAtWriter > 0 { report.problems.append("\(v.name): encoder dropped \(ws.framesDroppedAtWriter) frames") }
                for (t, n) in ws.audioBuffersDropped.sorted(by: { $0.key < $1.key }) where n > 0 { report.problems.append("\(v.name): audio \(t): \(n) buffers dropped at writer") }
            }
        }
        for a in config.audios {
            var r = TakeReport.Audio(name: a.name, kind: a.source.kind)
            let isMic = a.source.kind == .microphone
            if let m = c.mics[a.name] { r.driftCorrection = m.micDrift }
            if let t = c.tap, t.name == a.name {
                r.driftCorrection = t.tap.drift
                var st = t.tap.stats
                st.framesCaptured -= base.tap.framesCaptured; st.silenceFramesGenerated -= base.tap.silenceFramesGenerated; st.framesTrimmed -= base.tap.framesTrimmed
                let changes = (st.outputDeviceChanges ?? 0) - (base.tap.outputDeviceChanges ?? 0)
                st.outputDeviceChanges = changes > 0 ? changes : nil
                r.systemAudio = st
                if changes > 0 { report.problems.append("\(a.name): the Mac's sound output changed \(changes)× during the take; a moment of system audio around each change may be missing") }
            }
            if var d = r.driftCorrection, let b = base.drift[a.name] {
                d.discontinuities -= b.discontinuities; d.insertedFrames -= b.insertedFrames; d.droppedFrames -= b.droppedFrames; d.skippedFrames -= b.skippedFrames
                r.driftCorrection = d
            }
            if let d = r.driftCorrection, d.discontinuities > 0, isMic {
                report.problems.append("\(a.name): \(d.discontinuities) discontinuities (\(d.insertedFrames) frames of silence inserted, \(d.droppedFrames) dropped)")
            }
            if let wav = w.wavs[a.name] {
                // After finish: it drains the writer's queue, so these count everything that arrived.
                let sum = wav.finish(at: end)
                r.clock = sum.clock
                if !sum.wroteFile {
                    missing.insert("\(a.name).wav")
                    // A file that could not even be created (folder unwritable, disk full) is that, not silence.
                    report.problems.append("\(a.name).wav: " + (sum.failure.map { "could not be written (\($0)); there is no file" }
                                                                ?? "no audio arrived during the take; there is no file"))
                } else {
                    if let why = sum.failure { report.problems.append("\(a.name).wav: stopped being written (\(why))") }
                    let ms = Double(sum.paddedFrames) / sum.sampleRate * 1000
                    if ms > 10, isMic { report.problems.append("\(a.name).wav: first sample arrived \(Int(ms)) ms after t0 (padded with silence)") }
                    if sum.gapFrames > 0, isMic { report.problems.append("\(a.name).wav: \(sum.gapFrames) frames of silence filled into gaps") }
                    let tail = Double(sum.tailPaddedFrames) / sum.sampleRate
                    if tail > 0.25, isMic { report.problems.append(String(format: "%@.wav: the last %.1f s are silence (the mic stopped delivering)", a.name, tail)) }
                }
            }
            report.audios.append(r)
        }

        report.problems += seenWarnings.value.map(\.text)
        let saved: Result<Void, Error> = lock.withLock {
            guard var m = manifest else { return .success(()) }
            // A rating, note or marker saved to take.json while recording must survive this rewrite.
            if let disk = try? TakeManifest.load(config.folder) { m.rating = disk.rating ?? m.rating; m.note = disk.note ?? m.note }
            m.status = "complete"
            m.durationSeconds = duration
            m.files.removeAll { missing.contains($0.name) }
            m.report = report
            m.pid = nil
            manifest = m
            return Result { try m.save(to: config.folder) }
        }
        if case .failure(let e) = saved { report.problems.append("take.json could not be saved (\(e))") }
        lock.withLock {
            power?.release(); power = nil
            cap = Captures(); out = Writers(); _origin = nil
            phase = .idle
        }
        return report
    }

    /// Flags this moment of the running take. Saved to take.json at once (survives a crash).
    @discardableResult
    public func addMarker(_ label: String? = nil) throws -> TakeManifest.Marker {
        try lock.withLock {
            guard let origin = _origin, var m = manifest else { throw SnatchError.capture("not recording") }
            let marker = TakeManifest.Marker(seconds: max(0, (HostClock.now() - origin.host).seconds), label: label)
            m.markers = (m.markers ?? []) + [marker]
            try m.save(to: _config.folder)
            manifest = m
            return marker
        }
    }

    /// The Mac is going to sleep, or has woken, with a take running. The host clock stops while asleep, so the files
    /// have a cut there, not a gap; the devices may not come back. Both are marked so the take says what happened.
    public func noteSleep(waking: Bool) {
        guard let origin, HostClock.now() >= origin.host else { return }
        _ = try? addMarker(waking ? "Mac woke" : "Mac went to sleep")
        let t = max(0, (HostClock.now() - origin.host).seconds)
        let stamp = String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
        seenWarnings.mutate { seen in
            if !seen.contains(where: { $0.key == "sleep" }) { seen.append(("sleep", "at \(stamp): the Mac went to sleep during the take; the recording has a cut there")) }
        }
    }

    /// Audio peaks (dBFS, max over channels) since the last call, by output name: for fast UI meters.
    public func meterPeaks() -> [String: Double] {
        let c = lock.withLock { cap }
        var peaks: [String: Double] = [:]
        for (name, m) in c.mics { if let p = m.takeMicMeter() { peaks[name] = p.max() ?? -120 } }
        if let t = c.tap, let p = t.tap.takeMeter() { peaks[t.name] = p.max() ?? -120 }
        return peaks
    }

    /// Latest frame of a video output (display or camera), while capturing. For previews.
    public func latestFrame(_ name: String) -> CVPixelBuffer? {
        let c = lock.withLock { cap }
        if let cam = c.cameras[name] { return cam.latestCameraFrame }
        return c.screens.first { $0.name == name }?.capture.latestFrame
    }

    /// Latest frame of the first output of a kind (for "screen"/"camera" shorthands).
    public func latestFrame(kind: SourceKind) -> CVPixelBuffer? {
        config.videos.first { $0.source.kind == kind }.flatMap { latestFrame($0.name) }
    }

    /// The output whose device has this id, if this session is capturing it (so a preview never opens it twice).
    public func outputName(forSourceID id: String) -> String? {
        let c = config
        return c.videos.first { $0.source.id == id }?.name
    }

    /// Rates and warnings over the last interval. Read about once a second. Any number of callers may ask (the
    /// window, MCP get_status, the CLI): readings under half a second apart share one result, so no caller consumes
    /// the counters or the peak levels another was about to see.
    public func health() -> TakeHealth {
        healthLock.withLock {
            let now = HostClock.now().seconds
            if let l = lastHealth, now - l.at < 0.5 { return l.value }
            let h = computeHealth()
            lastHealth = (now, h)
            return h
        }
    }

    /// Holding `healthLock`.
    private func computeHealth() -> TakeHealth {
        let (config, c, w, origin) = lock.withLock { (_config, cap, out, _origin) }
        let now = HostClock.now()
        let elapsed = origin.map { max(0, (now - $0.host).seconds) } ?? 0
        let dt = monitor.interval(now: now.seconds, notBefore: origin?.host.seconds)
        var h = TakeHealth(elapsedSeconds: elapsed)
        let m = monitor
        var warned: [(key: String, text: String)] = []
        func warn(_ key: String, _ text: String) { warned.append((key, text)) }
        func silentFor(_ t: CMTime?) -> Double { t.map { (now - $0).seconds } ?? 0 }

        func video(_ name: String, delivered: Int, writer: VideoFileWriter?, fps: Double, captureDropped: Int = 0) {
            guard let writer else { return }
            let ws = writer.stats
            let v = TakeHealth.Video(
                name: name,
                deliveredFPS: Double(m.delta("\(name).delivered", delivered)) / dt,
                writtenFPS: Double(m.delta("\(name).written", ws.framesWritten)) / dt,
                encoderBacklog: writer.backlog,
                encoderStalls: m.delta("\(name).stalls", ws.encoderStalls),
                longestStallMs: ws.longestStallMs,
                dropped: ws.framesDroppedAtWriter + captureDropped)
            h.video.append(v)
            if let why = ws.failure {
                warn("\(name).writer", "\(name).mov has stopped being written (\(why)). Stop the take: nothing more of it is being saved.")
            }
            if m.sustained("\(name).backlog", Double(v.encoderBacklog) > fps / 2) {
                warn("\(name).backlog", "\(name): encoder is falling behind (\(v.encoderBacklog) frames queued). Lower resolution, fps or bitrate.")
            }
            if m.delta("\(name).dropped", v.dropped) > 0 { warn("\(name).dropped", "\(name): \(v.dropped) frames dropped") }
        }
        for v in config.videos {
            if let s = c.screens.first(where: { $0.name == v.name }) {
                let st = s.capture.stats
                video(v.name, delivered: st.framesDelivered, writer: w.video[v.name], fps: Double(v.fps))
                if m.delta("\(v.name).pool", st.copyPoolExhausted) > 0 {
                    warn("\(v.name).pool", "\(v.name): encoder stalled long enough to exhaust the frame buffer; motion may stutter")
                }
                // An idle screen sends nothing, so silence proves nothing; only the stream ending does.
                if let why = s.capture.failure { warn("\(v.name).failed", "\(v.name): \(why). The picture is frozen from there.") }
            } else if let cam = c.cameras[v.name] {
                let st = cam.cameraStats
                video(v.name, delivered: st.framesDelivered, writer: w.video[v.name], fps: st.fps, captureDropped: st.framesDroppedByCapture)
                let quiet = silentFor(cam.activity.lastVideoAt)
                if let why = cam.failure { warn("\(v.name).failed", "\(v.name): \(why). No picture is being recorded.") }
                else if quiet > 2 { warn("\(v.name).failed", "\(v.name): no picture from the camera for \(Int(quiet)) s. Unplugged, asleep or taken by another app?") }
            }
        }

        func audio(_ name: String, levels: AudioLevels?, drift: DriftStats?, isMic: Bool) {
            guard let levels else { return }
            let a = TakeHealth.Audio(name: name, peakDBFS: levels.peakDBFS, clippedSamples: levels.clippedSamples,
                                     devicePPM: drift?.devicePPM ?? 0, discontinuities: drift?.discontinuities ?? 0)
            h.audio.append(a)
            if a.clippedSamples > 0 { warn("\(name).clipping", "\(name): clipping. Turn the gain down.") }
            if let why = w.wavs[name]?.failure { warn("\(name).writer", "\(name).wav has stopped being written (\(why)). Stop the take: nothing more of it is being saved.") }
            guard isMic else { return }
            if let d = drift, m.delta("\(name).disc", d.discontinuities) > 0 {
                warn("\(name).dropout", "\(name): audio dropped out (device glitch); the gap was filled with silence")
            }
            // Quiet stretches are normal; a mic that hasn't picked up anything voice-loud 10 s into the take is not.
            if (a.peakDBFS.max() ?? -120) > -40 { heardMics.insert(name) }
            if origin != nil, !heardMics.contains(name), h.elapsedSeconds >= 10 {
                warn("\(name).unheard", "\(name): hasn't heard anything since the take started. Wrong mic, muted, or gain down?")
            }
        }
        for a in config.audios {
            if let mic = c.mics[a.name] {
                audio(a.name, levels: mic.takeMicLevels(), drift: mic.micDrift, isMic: true)
                let quiet = silentFor(mic.activity.lastAudioAt)
                if let why = mic.failure { warn("\(a.name).failed", "\(a.name): \(why). No sound is being recorded from it.") }
                else if quiet > 2 { warn("\(a.name).failed", "\(a.name): no sound from the mic for \(Int(quiet)) s. Unplugged or taken by another app?") }
            } else if let t = c.tap, t.name == a.name {
                audio(a.name, levels: t.tap.takeLevels(), drift: nil, isMic: false)
                if let why = t.tap.failure { warn("\(a.name).failed", "\(a.name): \(why)") }
            }
        }

        let estimate = Double(config.videos.map(\.bitrate).reduce(0, +)) / 8 + Double(config.audios.count + config.videos.map(\.audio.count).reduce(0, +)) * 48_000 * 2 * 3
        // Only a take has a folder of its own to measure. While monitoring the folder is the project's whole takes
        // folder, and walking it every second is wasted work.
        let measured = origin != nil && elapsed > 10 ? Double(HealthMonitor.folderBytes(config.folder)) / elapsed : nil
        h.dataRateMBps = (measured ?? estimate) / 1_000_000
        h.diskFreeBytes = HealthMonitor.diskFree(config.folder)
        if let free = h.diskFreeBytes, h.dataRateMBps > 0 {
            let minutes = Double(free) / (h.dataRateMBps * 1_000_000) / 60
            h.diskMinutesLeft = minutes
            if minutes < 15 { warn("disk", "Disk: only \(Int(minutes)) minutes of recording left") }
        }
        h.warnings = warned.map(\.text)
        // Only what happens during the take belongs in its report: not monitoring, not the countdown.
        if let origin, now >= origin.host {
            let stamp = String(format: "%d:%02d", Int(elapsed) / 60, Int(elapsed) % 60)
            seenWarnings.mutate { seen in
                for wn in warned where !seen.contains(where: { $0.key == wn.key }) { seen.append((wn.key, "at \(stamp): \(wn.text)")) }
            }
        }
        return h
    }

    /// Pre-roll: wait until every source is actually producing samples (system audio taps can take ~2.5 s).
    private func waitUntilAllDelivering(_ c: Captures, timeout: Double) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            var waiting: [String] = []
            for s in c.screens where s.capture.firstFrameAt == nil { waiting.append(s.name) }
            for (name, cam) in c.cameras where cam.firstVideoAt == nil { waiting.append(name) }
            for (name, m) in c.mics where m.firstAudioAt == nil { waiting.append(name) }
            // System audio is not awaited: the tap only delivers while something plays; silence is generated instead.
            if waiting.isEmpty { return }
            if Date() > deadline {
                var hint = ""
                if waiting.contains(where: { c.cameras[$0] != nil }) {
                    hint = ". A camera that sends nothing is usually in use by another app, a virtual camera whose app isn't running, or a built-in camera with the lid closed"
                }
                throw SnatchError.capture("no samples from \(waiting.sorted().joined(separator: ", ")) after \(timeout)s\(hint)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
