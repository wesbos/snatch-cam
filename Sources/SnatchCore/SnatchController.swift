import CoreGraphics
import Foundation

/// The one object the CLI, MCP server and (later) UI drive: library + at most one running take.
public final class SnatchController: @unchecked Sendable {
    public let library: Library
    private var session: TakeSession?
    /// Captures running without a take (previews and meters). Record reuses it when the scene is unchanged.
    private var monitor: (session: TakeSession, scene: Data, project: Int)?
    private var activeTake: (project: Project, number: Int, folder: URL)?
    private let lock = NSLock()

    public let pipeline: PostTakePipeline
    private var postTasks: [Task<Void, Never>] = []

    public init(library: Library) {
        self.library = library
        pipeline = PostTakePipeline(library: library)
    }

    /// Transcribes and summarises a finished take in the background (status in TakeRecord.pipeline).
    /// Takes are processed one at a time, in order: a batch re-transcription doesn't upload ten files at once.
    public func processInBackground(folder: String, provider: String? = nil) {
        // A take whose indexing failed at stop gets another chance here, instead of never being transcribed.
        guard let t = (try? library.take(folder: folder)) ?? (try? library.indexTake(at: folder)) else { return }
        try? library.setPipeline(PipelineStatus.queued, take: t.id)
        lock.withLock {
            let previous = postTasks.last
            let task = Task.detached { [pipeline] in
                await previous?.value
                _ = try? await pipeline.process(t, provider: provider)
            }
            postTasks.append(task)
        }
    }

    /// Waits for background post-take work (e.g. before the process exits).
    public func waitForBackgroundWork() async {
        for t in lock.withLock({ postTasks }) { await t.value }
    }

    public struct Started: Codable, Sendable {
        public var project: String
        public var take: Int
        public var folder: String
        public var startTimecode: String?
        public var sources: [Scene.Resolution]
        /// Frame zero (wall clock): the files start here, a little after start() returns (or after a countdown).
        public var startsAt: Date?
    }

    public struct Stopped: Codable, Sendable {
        public var project: String
        public var take: Int
        public var folder: String
        public var durationSeconds: Double?
        public var problems: [String]
        public var report: TakeReport
    }

    public struct Status: Codable, Sendable {
        public var recording: Bool
        public var project: String?
        public var take: Int?
        public var folder: String?
        public var health: TakeHealth?
    }

    public var isRecording: Bool { lock.withLock { session != nil } }

    /// Starts a take in the current project (or `projectName`) using its scene, optionally overridden.
    /// `lead`: seconds from now to frame zero (a countdown); default half a second so every writer is open first.
    public func start(projectName: String? = nil, scene override: Scene? = nil, lead: Double? = nil) async throws -> Started {
        guard !isRecording else { throw SnatchError.capture("already recording") }
        guard let project = try projectName.map({ try library.findProject($0) }) ?? library.currentProject() else {
            throw SnatchError.notFound(projectName.map { "project \"\($0)\"" } ?? "no current project; create one first")
        }
        let scene = override ?? project.scene
        guard !scene.isEmpty else { throw SnatchError.capture("the scene has no sources; set some first") }
        // A sleeping display is missing from the display list: wake displays before matching sources.
        if !scene.outputs(.display).isEmpty { await PowerAssertion.wakeDisplays() }
        let (number, folder) = try library.newTakeFolder(in: project)
        let (config, resolutions) = try scene.makeConfig(folder: folder)
        // Reuse the monitoring captures if they are for this exact scene: recording starts with no device reopen.
        let key = scene.fingerprint
        let reused: TakeSession? = lock.withLock {
            guard let m = monitor, m.scene == key, m.project == project.id else { return nil }
            monitor = nil
            return m.session
        }
        if reused == nil { await stopMonitoring() }
        let s = reused ?? TakeSession(config: config)
        lock.withLock { session = s; activeTake = (project, number, folder) }
        do {
            if reused != nil { try await s.beginTake(folder: folder, lead: lead) } else { try await s.start(lead: lead) }
        } catch {
            lock.withLock { session = nil; activeTake = nil }
            // Leave nothing half-made behind: the folder only has a manifest if start got that far.
            if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("take.json").path) {
                try? FileManager.default.removeItem(at: folder)
            }
            throw error
        }
        try? library.indexTake(folder: folder, project: project)
        try? library.setCurrent(project.id)
        return Started(project: project.name, take: number, folder: folder.path,
                       startTimecode: try? TakeManifest.load(folder).startTimecode, sources: resolutions, startsAt: s.originWall)
    }

    public func stop() async throws -> Stopped {
        guard let (s, take) = lock.withLock({ session.flatMap { s in activeTake.map { (s, $0) } } }) else {
            throw SnatchError.capture("not recording")
        }
        defer { lock.withLock { session = nil; activeTake = nil } }
        let report = try await s.stop()
        let rec = try? library.indexTake(folder: take.folder, project: take.project)
        return Stopped(project: take.project.name, take: take.number, folder: take.folder.path,
                       durationSeconds: rec?.durationSeconds, problems: report.problems, report: report)
    }

    @discardableResult
    public func addMarker(_ label: String? = nil) throws -> TakeManifest.Marker {
        guard let s = lock.withLock({ session }) else { throw SnatchError.capture("not recording") }
        return try s.addMarker(label)
    }

    // MARK: Monitoring

    /// Opens the current project's sources without recording, for previews and meters. Replaces any previous
    /// monitor. Not needed for recording; it only makes Record instant and shows what will be recorded.
    public func startMonitoring() async throws {
        guard !isRecording else { return }
        guard let project = try library.currentProject(), !project.scene.isEmpty else { await stopMonitoring(); return }
        let key = project.scene.fingerprint
        if let m = lock.withLock({ monitor }), m.scene == key, m.project == project.id { return }
        await stopMonitoring()
        let (config, _) = try project.scene.makeConfig(folder: project.takesFolder)
        let s = TakeSession(config: config)
        try await s.startCaptures()
        lock.withLock { monitor = (s, key, project.id) }
    }

    public func stopMonitoring() async {
        guard let m = lock.withLock({ () -> (session: TakeSession, scene: Data, project: Int)? in let m = monitor; monitor = nil; return m }) else { return }
        await m.session.stopCaptures()
    }

    /// The session whose captures are live: the recording take, else the monitor.
    public var liveSession: TakeSession? { lock.withLock { session ?? monitor?.session } }

    public func status() -> Status {
        let (s, take) = lock.withLock { (session, activeTake) }
        return Status(recording: s != nil, project: take?.project.name ?? (try? library.currentProject())?.name,
                      take: take?.number, folder: take?.folder.path, health: s?.health())
    }

    /// A JPEG of a scene source: an output name ("SCREEN 2", "TALKING HEAD"), "screen"/"display" or "camera" for
    /// the first of that kind, or a device name from list_sources.
    public func previewFrame(_ which: String, maxSide: Int = 1280) async throws -> Data {
        let catalog = SourceCatalog.all()
        let scene = (try? library.currentProject())?.scene ?? Scene()
        let resolved = scene.resolve(catalog: catalog)
        let lower = which.lowercased()
        let output = scene.videos.first { $0.name.lowercased() == lower }
            ?? (["screen", "display"].contains(lower) ? scene.outputs(.display).first : nil)
            ?? (lower == "camera" ? scene.outputs(.camera).first : nil)
        var source = output.flatMap { resolved[$0.key]?.source }
        if source == nil { source = DeviceMatcher.find(which, kind: .display, in: catalog) ?? DeviceMatcher.find(which, kind: .camera, in: catalog) }
        guard let source else { throw SnatchError.notFound("no display or camera matches \"\(which)\"") }
        // The live capture's frame when this source is being monitored or recorded (no second camera open).
        if let output, let pb = liveSession?.latestFrame(output.name) { return try Preview.jpeg(pixelBuffer: pb, maxSide: maxSide) }
        switch source.kind {
        case .display:
            guard let id = CGDirectDisplayID(source.id) else { throw SnatchError.notFound("display id") }
            return try await Preview.display(id, maxSide: maxSide)
        case .camera:
            return try await Preview.camera(uniqueID: source.id, maxSide: maxSide)
        default: throw SnatchError.capture("\(source.name) has no picture")
        }
    }

    /// Finishes interrupted takes in every project and re-indexes them. Run at launch.
    public func recoverAll() async -> [Recovery.Result] {
        var out: [Recovery.Result] = []
        for p in (try? library.projects()) ?? [] {
            for t in Recovery.findInterrupted(under: p.takesFolder, depth: 1) {
                if let r = try? await Recovery.recover(t) { out.append(r) }
                _ = try? library.indexTake(folder: t, project: p)
            }
        }
        return out
    }
}
