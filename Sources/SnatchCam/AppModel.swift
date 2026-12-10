import AVFoundation
import CoreImage
import Observation
import SnatchCore
import SwiftUI

enum GridMode: String, CaseIterable {
    case off, thirds, center, safe, wide = "16:9", vertical = "9:16"
    var title: String {
        switch self {
        case .off: "Off"
        case .thirds: "Rule of thirds"
        case .center: "Centre"
        case .safe: "Title safe (90%)"
        case .wide: "16:9 frame"
        case .vertical: "9:16 frame (vertical crop)"
        }
    }
}

/// UI state over SnatchController. Everything the window shows comes from here.
@MainActor @Observable
final class AppModel {
    let library: Library
    let controller: SnatchController

    var projects: [Project] = []
    var project: Project? { didSet { projectEpoch += 1; resolveScene() } }
    var catalog: [SourceInfo] = [] { didSet { resolveScene() } }
    var takes: [TakeRecord] = [] { didSet { takesEpoch += 1 } }

    var recording = false
    /// Frame zero has passed: the files are really recording. Red UI only shows when this is true.
    var live = false
    /// Seconds left before frame zero (a countdown, or the short lead); nil when not counting down.
    var countdown: Double?
    /// Seconds of countdown before each take (Settings › Recording); 0 = off.
    var countdownSetting: Int = UserDefaults.standard.integer(forKey: "recordCountdown") {
        didSet { UserDefaults.standard.set(countdownSetting, forKey: "recordCountdown") }
    }
    /// Armed mics that haven't heard anything yet (no peak above `heardLevel` since they started). Quiet stretches
    /// are normal; a mic that has never picked up a voice is the wrong one, muted, or has no gain.
    var unheardMics: [(name: String, device: String)] = []
    /// Mic output names that have heard something since their captures were opened (monitoring included: a take
    /// that reuses the monitoring captures keeps what they heard).
    @ObservationIgnored private var heard: Set<String> = []
    /// The session `heard` is about. Weak, not an ObjectIdentifier: a new session can be allocated at the address of
    /// the one just closed, and would inherit "heard".
    @ObservationIgnored private weak var heardSession: TakeSession?
    /// A voice near a mic peaks well above this; room noise and a far-off voice stay below it.
    static let heardLevel = -40.0

    private func updateUnheardMics() {
        guard controller.liveSession != nil else { if !unheardMics.isEmpty { unheardMics = [] }; return }
        let list = connectedScene.audios.filter { $0.kind == .microphone && !heard.contains($0.name) }
            .map { (name: $0.name, device: SourceRow.shortName(resolved[$0.key]?.source ?? $0.source)) }
        if list.map(\.name) != unheardMics.map(\.name) { unheardMics = list }
    }

    /// Says it through VoiceOver: the countdown and the silent-mic banner are otherwise only drawn.
    private func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        AccessibilityNotification.Announcement(text).post()
    }
    @ObservationIgnored private var announcedCount: Int?
    @ObservationIgnored private var announcedSilentMic = false

    /// Between pressing Record and the engine having frame zero (opening devices, waiting for every source).
    var starting = false
    /// Between pressing Stop and the files being closed.
    var stopping = false
    /// Getting ready to record: starting, or counting down to frame zero.
    var preparing: Bool { starting || (recording && !live) }
    var takeNumber: Int?
    var recordStart: Date?
    var elapsed: TimeInterval = 0
    var health: TakeHealth?
    var busy = false
    var message: String?
    var lastProblems: [String] = []
    /// False when ⌥⌘R could not be registered (another app owns it).
    var hotKeyWorks = true

    /// Show an error in the message bar and report it.
    func fail(_ error: Error, _ context: String = "app") {
        message = "\(error)"; lastProblems = []
        Telemetry.capture(error, context)
    }

    var previewsOn = true
    var previewOff: Set<String> = []
    var grid: GridMode = .thirds
    var frames: [String: CGImage] = [:]
    /// Meter levels with peak decay (dBFS), by output name.
    var meters: [String: Double] = [:]
    /// Smoothed written fps per video output, for the tile chips.
    var fps: [String: Double] = [:]

    enum TakesPlacement: String { case hidden, drawer, window }
    /// Takes browse as a drawer under the previews, or popped out into their own window.
    var takesPlacement: TakesPlacement = .hidden
    /// Where ⌘T opens Takes: the last place they were shown.
    var takesPrefersWindow = UserDefaults.standard.bool(forKey: "takesPrefersWindow") {
        didSet { UserDefaults.standard.set(takesPrefersWindow, forKey: "takesPrefersWindow") }
    }
    var drawerHeight: Double = UserDefaults.standard.object(forKey: "takesDrawerHeight") as? Double ?? 380 {
        didSet { UserDefaults.standard.set(drawerHeight, forKey: "takesDrawerHeight") }
    }
    var showTakes: Bool {
        get { takesPlacement != .hidden }
        set { takesPlacement = newValue ? (takesPrefersWindow ? .window : .drawer) : .hidden }
    }
    /// The main window is on screen (it holds the drawer). False after it is closed: the app lives on in the menu bar
    /// while a take, an import or a transcription is running.
    var mainWindowOpen = false
    /// Takes are really on screen: a drawer only counts while there is a main window to hold it.
    var takesVisible: Bool { takesPlacement == .window || (takesPlacement == .drawer && mainWindowOpen) }
    /// Work that closing the last window must not cut off.
    var hasBackgroundWork: Bool { recording || busy || controller.isRecording || importProgress != nil || anyTranscribing }
    /// A take waiting for the user to confirm it goes to the Trash.
    var pendingTrash: TakeRecord?
    var showProjects = false
    var showPermissions = false
    /// Headless snapshot runs never show sheets.
    var snapshotting = CommandLine.arguments.contains("--snapshot")
    /// An armed source's permission is not granted (the header shield). Re-read every second, so it follows changes
    /// made in System Settings and to what is armed.
    var permissionsMissing = false

    /// MCP for agents, served by the app so agents and the window share one engine.
    private var mcpHTTP: MCPHTTPServer?
    var mcpPort: UInt16? { mcpHTTP?.port }
    /// Settings › Agents. Off: no listener and no endpoint file, so nothing else on this Mac can drive the recorder
    /// (or fetch preview frames) with the app's camera, microphone and screen permissions.
    var mcpEnabled: Bool = UserDefaults.standard.object(forKey: "mcpServer") as? Bool ?? true {
        didSet { UserDefaults.standard.set(mcpEnabled, forKey: "mcpServer"); applyMCPSetting() }
    }

    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var ticker: Timer?
    /// Free space on the volume that takes are written to (refreshed every 3 s).
    var diskFree: Int64?
    private var tick = 0

    init() throws {
        library = try Library()
        controller = SnatchController(library: library)
        reload()
        permissionsMissing = !missingPermissions.isEmpty
    }

    // MARK: Data

    func reload() {
        projects = (try? library.projects()) ?? []
        project = try? library.currentProject()
        // Sources are armed per project, so there must always be one: reuse the last used, or start one.
        if project == nil {
            do {
                if let last = projects.first { try library.setCurrent(last.id) }
                else {
                    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
                    _ = try library.createProject(name: "Recording \(f.string(from: Date()))")
                }
            } catch { fail(error) }
            projects = (try? library.projects()) ?? []
            project = try? library.currentProject()
        }
        catalog = SourceCatalog.all()
        takes = project.flatMap { try? library.takes(project: $0.id) } ?? []
        // Tabs: keep only projects that still exist, and always show the current one.
        var open = openProjectIDs.filter { id in projects.contains { $0.id == id } }
        if let p = project, !open.contains(p.id) { open.append(p.id) }
        if open != openProjectIDs { openProjectIDs = open }
    }

    // MARK: Project tabs

    /// Projects open as tabs in the header, in tab order.
    var openProjectIDs: [Int] = (UserDefaults.standard.array(forKey: "openProjects") as? [Int]) ?? [] {
        didSet { UserDefaults.standard.set(openProjectIDs, forKey: "openProjects") }
    }

    var openProjects: [Project] { openProjectIDs.compactMap { id in projects.first { $0.id == id } } }

    func closeTab(_ id: Int) {
        guard openProjectIDs.count > 1 else { return }
        if id == project?.id {
            guard !recording else { message = "Stop recording first"; return }
            let i = openProjectIDs.firstIndex(of: id) ?? 0
            let next = openProjectIDs[i == openProjectIDs.count - 1 ? i - 1 : i + 1]
            if let p = projects.first(where: { $0.id == next }) { switchProject(p) }
        }
        openProjectIDs.removeAll { $0 == id }
    }

    func switchToTab(_ index: Int) {
        let open = openProjects
        guard index < open.count, open[index].id != project?.id else { return }
        switchProject(open[index])
    }

    var scene: SnatchCore.Scene { project?.scene ?? SnatchCore.Scene() }

    /// Recover crashed takes, then start monitoring so previews and meters are live.
    func launch() async {
        await PowerAssertion.wakeDisplays(expecting: 1, timeout: 3)
        // Anything marked as running by a process that is gone was cut off. A live `snatch` CLI's work is left alone.
        library.markAbandonedPipelines()
        // Keys saved by an earlier build trust only that program: re-save them so the app and CLI share them (once).
        if !snapshotting { Credentials.shareExistingKeys() }
        if !snapshotting { watchCards(); watchSleep() }
        reload()
        // Ask for permissions in one place first; starting the captures would fire the prompts in random order.
        let firstRun = !UserDefaults.standard.bool(forKey: "onboarded")
        if !snapshotting { UserDefaults.standard.set(true, forKey: "onboarded") }
        // Only what the armed sources need: a screen-and-mic setup is never asked for the camera.
        let missing = !missingPermissions.isEmpty
        if missing || (firstRun && !snapshotting) { showPermissions = true }
        if !missing { await restartMonitoring() }
        startTicker()
        applyMCPSetting()
        // Last, and in the background: after a crash in a long take this copies gigabytes, and the window,
        // monitoring and the MCP endpoint must not wait for it.
        Task { await recoverInterruptedTakes() }
    }

    /// Finishes takes a crash or power loss cut off, saying so while it works and what could not be finished.
    private func recoverInterruptedTakes() async {
        let count = controller.interruptedTakes().count
        guard count > 0 else { return }
        message = "Recovering \(count) interrupted take\(count == 1 ? "" : "s")…"
        let summary = await controller.recoverAll()
        reload()
        message = Self.recoveryMessage(summary)
        lastProblems = summary.failed
    }

    /// nil when there was nothing to say (every take was someone else's to recover).
    static func recoveryMessage(_ s: Recovery.Summary) -> String? {
        func takes(_ n: Int) -> String { "\(n) interrupted take\(n == 1 ? "" : "s")" }
        switch (s.recovered.count, s.failed.count) {
        case (0, 0): return nil
        case (let ok, 0): return "Recovered \(takes(ok))"
        case (0, let bad): return "Could not recover \(takes(bad)) (tried again at next launch)"
        case (let ok, let bad): return "Recovered \(takes(ok)); \(bad) could not be finished (tried again at next launch)"
        }
    }

    func shutdown() { mcpHTTP?.stop() }

    /// Starts or stops the MCP server to match the setting (at launch, and when the toggle changes).
    private func applyMCPSetting() {
        guard mcpEnabled else { mcpHTTP?.stop(); mcpHTTP = nil; return }
        guard mcpHTTP == nil else { return }
        let http = MCPHTTPServer(mcp: MCPServer(controller: controller))
        do { try http.start(); mcpHTTP = http } catch { message = "MCP server: \(error)"; Telemetry.capture(error, "mcp") }
    }

    /// Follows changes made by agents over MCP (they drive the same controller).
    private func syncWithController() {
        // While this window is starting or stopping a take itself, it sets its own state. A take an agent started is
        // adopted only once it has a frame zero: while its devices are still opening nothing is being written, and
        // the red "recording" UI must not say otherwise.
        guard !busy else { return }
        let live = controller.isRecording
        if !recording, let since = controller.recordingSince {
            recording = true; takeNumber = controller.status().take
            recordStart = since
            reload()
        } else if !live && recording {
            recording = false; self.live = false; countdown = nil; recordStart = nil; takeNumber = nil; health = nil
            reload()
            Task { await restartMonitoring() }
        }
    }

    /// The Mac slept: the wall-clock timer must not count the time asleep (the files do not), and capture sessions
    /// opened before the sleep cannot be trusted afterwards.
    private func watchSleep() {
        let nc = NSWorkspace.shared.notificationCenter
        mountObservers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleptAt = Date() }
        })
        mountObservers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let slept = self.sleptAt, let start = self.recordStart { self.recordStart = start.addingTimeInterval(Date().timeIntervalSince(slept)) }
                self.sleptAt = nil
                if self.recording { self.message = "The Mac slept during this take. Check the sources are still live, or stop and start again." }
                Task { await self.restartMonitoring(force: true) }
            }
        })
    }
    private var sleptAt: Date?

    func restartMonitoring(force: Bool = false) async {
        guard !recording else { return }
        setCatalog(SourceCatalog.all())
        // Opening a capture without its permission makes macOS show its prompt again on every retry. Only the
        // permissions screen asks.
        let blocked = missingPermissions
        if permissionsMissing != !blocked.isEmpty { permissionsMissing = !blocked.isEmpty }
        if !blocked.isEmpty {
            await controller.stopMonitoring()
            // Not retried on a timer: the once-a-second permission check restarts monitoring when it is granted.
            setMonitorError("\(blocked.map(\.title).joined(separator: ", ")) not allowed — open Permissions (shield icon or File › Permissions…)", retry: false)
            return
        }
        do { try await controller.startMonitoring(force: force); setMonitorError(nil, retry: false) } catch is CancellationError {} catch {
            // Reported once per failure, not once per retry.
            if monitorError != "\(error)" { Telemetry.capture(error, "monitor") }
            setMonitorError("\(error)", retry: true)
        }
    }

    /// Records why monitoring isn't running and when to try again: soon at first, then every minute at most (each
    /// try opens the devices, and one that another app holds takes seconds to give up).
    private func setMonitorError(_ text: String?, retry: Bool) {
        if monitorError != text { monitorError = text }
        if text == nil, monitorErrorDismissed != nil { monitorErrorDismissed = nil }
        monitorRetryDelay = retry ? min(60, max(4, monitorRetryDelay * 2)) : 0
        monitorRetryAt = retry ? Date().addingTimeInterval(monitorRetryDelay) : nil
    }

    /// The Retry button: now, and the wait between tries starts over.
    func retryMonitoring() {
        monitorErrorDismissed = nil; monitorRetryDelay = 0; monitorRetryAt = nil
        Task { await restartMonitoring() }
    }

    /// The permissions the armed sources need.
    var neededPermissions: [Permission] {
        var p: [Permission] = []
        if !scene.outputs(.display).isEmpty { p.append(.screen) }
        if !scene.outputs(.camera).isEmpty { p.append(.camera) }
        if !scene.outputs(.microphone).isEmpty { p.append(.microphone) }
        return p
    }

    /// The ones of those that are not granted: nothing is opened (monitoring or a take) until they are.
    var missingPermissions: [Permission] { neededPermissions.filter { $0.status != .granted } }

    /// Why monitoring isn't running (a device another app holds, a missing permission). It stays set until monitoring
    /// runs again: closing the message bar only hides the text. Retried as devices come and go, and on a timer.
    var monitorError: String?
    /// The error whose bar the user closed. A different error shows again.
    var monitorErrorDismissed: String?
    var monitorErrorShown: String? { monitorError == monitorErrorDismissed ? nil : monitorError }
    @ObservationIgnored private var monitorRetryAt: Date?
    @ObservationIgnored private var monitorRetryDelay = 0.0

    /// Armed outputs whose device is not here now: they are skipped until it returns.
    var awayOutputs: [SceneOutput] { scene.outputs.filter { !isConnected($0) } }

    // MARK: Sources

    /// Which connected device each output is using now. Worked out when the project or the devices change, not on
    /// each read: rows, tiles and the footer read it many times per redraw, and resolving matches every output
    /// against every device.
    private(set) var resolved: [String: SnatchCore.Scene.Match] = [:]

    private func resolveScene() {
        var sc = scene
        resolved = sc.resolve(catalog: catalog)
        let away = Set(sc.outputs.filter { !isConnected($0) }.map(\.key))
        sc.outputs.removeAll { away.contains($0.key) }
        for i in sc.outputs.indices { sc.outputs[i].audio.removeAll { away.contains($0) } }
        connectedScene = sc
    }

    /// Asks for a folder (for new projects).
    static func chooseFolder(prompt: String, from start: URL?) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.allowsMultipleSelection = false; p.prompt = prompt
        p.directoryURL = start
        return p.runModal() == .OK ? p.url : nil
    }

    // MARK: External cameras

    /// Camera cards mounted now (scanned), newest mount first.
    var cards: [ExternalMedia.Card] = []
    var showImport = false
    /// Clip path → copy progress 0…1 while importing; nil when idle.
    var importProgress: [String: Double]?
    var importDone: [String] = []
    private var mountObservers: [Any] = []

    func watchCards() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            mountObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.rescanCards() }
            })
        }
        Task { await rescanCards() }
    }

    func rescanCards() async {
        var found: [ExternalMedia.Card] = []
        for v in ExternalMedia.cards() { found.append(await ExternalMedia.scan(v)) }
        cards = found
    }

    /// What's on the mounted cards for the current project.
    var importSuggestions: [ExternalMedia.Suggestion] {
        cards.flatMap { ExternalMedia.suggest($0, takes: takes, library: library) }
    }

    func importClips(_ chosen: [ExternalMedia.Suggestion]) {
        guard importProgress == nil, let project else { return }
        importProgress = Dictionary(uniqueKeysWithValues: chosen.map { ($0.clip.path, 0) })
        importDone = []
        let lib = library, cards = cards
        Task.detached { [weak self] in
            var failed: [String] = []
            var standalone: [URL] = []
            for s in chosen {
                // By the card's id: the path of /Volumes/Untitled is also the start of /Volumes/Untitled 1's.
                guard let card = cards.first(where: { $0.volumeUUID == s.volumeUUID }) ?? cards.first(where: { s.clip.path.hasPrefix($0.volume.path + "/") }) else {
                    failed.append("\(s.clip.name): its card is no longer connected")
                    continue
                }
                do {
                    let dest = try await ExternalMedia.importClip(s, card: card, project: project, library: lib) { [weak self] p in
                        Task { @MainActor [weak self] in self?.importProgress?[s.clip.path] = p }
                    }
                    await MainActor.run { [weak self] in self?.importDone.append(s.clip.path) }
                    // Clips outside a take get their own transcript (a take already has its mic's).
                    if s.take == nil { standalone.append(dest) }
                } catch { failed.append("\(s.clip.name): \(error)") }
            }
            await MainActor.run { [weak self, failed, standalone] in
                guard let self else { return }
                self.importProgress = nil
                self.refreshTakes()
                let ok = chosen.count - failed.count
                self.message = "Imported \(ok) clip\(ok == 1 ? "" : "s")" + (failed.isEmpty ? "" : ", \(failed.count) failed")
                    + (standalone.isEmpty ? "" : " · transcribing \(standalone.count) in the background")
                self.lastProblems = failed
            }
            let pipeline = PostTakePipeline(library: lib)
            for url in standalone { _ = try? await pipeline.transcribeClip(url) }
        }
    }

    // MARK: Hidden inputs

    /// Inputs the user never uses, by kind and name (stable across reconnects and USB ports).
    var hiddenSources: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "hiddenSources") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenSources).sorted(), forKey: "hiddenSources") }
    }

    static func hideKey(_ s: SourceInfo) -> String { "\(s.kind.rawValue):\(s.name)" }

    /// Armed inputs always show, even if hidden.
    func isHidden(_ s: SourceInfo) -> Bool { hiddenSources.contains(Self.hideKey(s)) && !isArmed(s) }

    func setHidden(_ s: SourceInfo, _ hidden: Bool) {
        if hidden { hiddenSources.insert(Self.hideKey(s)) } else { hiddenSources.remove(Self.hideKey(s)) }
    }

    /// The scene as it will record now: only devices that are here.
    private(set) var connectedScene = SnatchCore.Scene()

    /// Whether an armed output's device is here now (away ones are skipped and hidden until they return).
    func isConnected(_ o: SceneOutput) -> Bool { o.kind == .systemAudio || resolved[o.key] != nil }

    /// The scene output recording this device, if it is armed.
    func output(for s: SourceInfo) -> SceneOutput? {
        if s.kind == .systemAudio { return scene.outputs(.systemAudio).first }
        let r = resolved
        return scene.outputs(s.kind).first { r[$0.key]?.source.id == s.id }
    }

    func isArmed(_ s: SourceInfo) -> Bool { output(for: s) != nil }

    /// How a stored source was found now (to show the "re-matched" link icon).
    func matchTier(_ s: SourceInfo) -> MatchTier? {
        guard let o = output(for: s), o.kind != .systemAudio else { return nil }
        return resolved[o.key]?.tier
    }

    /// Arms/disarms a device. Any number of each kind can be armed; each becomes its own file.
    func toggle(_ s: SourceInfo) {
        guard !recording else { return }
        guard var p = project else { message = "No project — create one with ⌘P"; return }
        if let o = output(for: s) { p.scene.remove(o.key) } else { p.scene.add(s) }
        do {
            try library.updateScene(p.scene, project: p.id)
            project = p
            Task { await restartMonitoring() }
        } catch { fail(error) }
    }

    /// Embeds an audio output in a movie, or takes it out.
    func setEmbedded(_ audio: SceneOutput, in video: SceneOutput, _ on: Bool) {
        updateScene { $0.setEmbedded(audio.key, in: video.key, on) }
    }

    /// Edits the scene (settings popover). Saved at once; monitoring restarts after edits settle, so Record can
    /// still reuse the open captures.
    func updateScene(_ change: (inout SnatchCore.Scene) -> Void) {
        guard var p = project, !recording else { return }
        change(&p.scene)
        do { try library.updateScene(p.scene, project: p.id); project = p } catch { message = "\(error)"; return }
        sceneEdit?.cancel()
        sceneEdit = Task {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { await restartMonitoring() }
        }
    }
    private var sceneEdit: Task<Void, Never>?

    func addMarker() {
        guard recording else { return }
        do { let m = try controller.addMarker(); message = "Marker at \(duration(m.seconds))"; lastProblems = [] } catch { fail(error, "marker") }
    }

    /// A take queued or being transcribed by this app (not by a `snatch` CLI, which is stopped from its terminal).
    func canCancelTranscription(_ t: TakeRecord) -> Bool { controller.pipeline.isBusy(folder: t.folder) }

    /// Takes it out of the queue or stops it; it becomes "interrupted" and can be run again.
    func cancelTranscription(_ t: TakeRecord) {
        if controller.pipeline.cancel(folder: t.folder) { message = String(format: "Transcription of take %03d cancelled", t.number); lastProblems = [] }
        reload()
    }

    /// Stop and mark the take bad in one go (⌥⌘B).
    func stopAsBad() {
        guard recording, !busy else { return }
        badOnStop = true
        toggleRecording()
    }
    private var badOnStop = false

    func switchProject(_ p: Project) {
        guard !recording else { message = "Stop recording first"; return }
        do { try library.setCurrent(p.id) } catch { fail(error, "project") }
        reload()
        clearFrames()
        Task { await restartMonitoring() }
    }

    func createProject(_ name: String, in parent: URL? = nil) {
        guard !recording else { message = "Stop recording first"; lastProblems = []; return }
        do {
            _ = try library.createProject(name: name, folder: parent?.appendingPathComponent(name))
            reload()
            Task { await restartMonitoring() }
        } catch { fail(error) }
    }

    // MARK: Recording

    func toggleRecording() {
        guard !busy else { return }
        // Starting would open the captures and put the system prompt up mid-start, and the start then fails after
        // 5 s as "no samples". Only the permissions screen asks.
        if !recording {
            let blocked = missingPermissions
            if !blocked.isEmpty {
                permissionsMissing = true
                message = "\(blocked.map(\.title).joined(separator: ", ")) not allowed: nothing was recorded. Allow \(blocked.count == 1 ? "it" : "them") in Permissions, then press Record again."
                lastProblems = []
                // The hot key works from any app: bring the sheet to the front.
                if !snapshotting { showPermissions = true; NSApp.activate() }
                return
            }
        }
        busy = true
        Task {
            defer { busy = false }
            if recording {
                stopping = true
                defer { stopping = false }
                do {
                    let s = try await controller.stop()
                    lastProblems = s.problems
                    message = s.problems.isEmpty ? String(format: "Take %03d saved · %@", s.take, duration(s.durationSeconds ?? 0))
                                                 : "Take \(s.take) saved with \(s.problems.count) problem\(s.problems.count == 1 ? "" : "s")"
                    if !s.problems.isEmpty { Telemetry.capture(message: message ?? "", problems: s.problems, "take") }
                    if badOnStop {
                        // Rejected as it was stopped: not uploaded and paid for. It can still be transcribed from the
                        // Takes list. Indexed here if that failed at stop, so the rating is not lost with it.
                        if let t = (try? library.take(folder: s.folder)) ?? (try? library.indexTake(at: s.folder)) { setRating(t, .bad) }
                    } else {
                        controller.processInBackground(folder: s.folder)
                    }
                } catch SnatchError.cancelled {
                    // Stopped during the countdown. The engine decides this from the take's own clock (was frame zero
                    // reached?), never from what the window happened to be showing, and it has already removed the take.
                    message = "Cancelled"; lastProblems = []
                } catch { fail(error) }
                badOnStop = false
                recording = false; live = false; countdown = nil; recordStart = nil; takeNumber = nil; health = nil
                reload()
                await restartMonitoring()
            } else {
                starting = true
                defer { starting = false }
                do {
                    let lead = countdownSetting > 0 ? Double(countdownSetting) : nil
                    let s = try await controller.start(lead: lead)
                    // Red, the timer and "live" all start at frame zero, not when the button was pressed.
                    recordStart = s.startsAt ?? Date()
                    recording = true; live = false; takeNumber = s.take; message = nil; lastProblems = []
                    reload()
                } catch {
                    fail(error)
                    recording = false; live = false; countdown = nil; recordStart = nil; takeNumber = nil; health = nil
                    // A failed start may have closed the captures: bring previews and meters back.
                    await restartMonitoring()
                }
            }
        }
    }

    // MARK: Live updates

    private func startTicker() {
        ticker?.invalidate()
        let t = Timer(timeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTick() }
        }
        // Common modes: a default-mode timer stops while a menu is open or a control is being dragged, which froze the
        // countdown and the take's clock (and anything that reads them) until the menu closed.
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    /// Twelve times a second. Everything it publishes is assigned only when it changed: an assignment redraws every
    /// view that reads the property, changed or not.
    private func onTick() {
        tick += 1
        syncWithController()
        if let start = recordStart {
            let t = Date().timeIntervalSince(start)
            // Whole seconds: the timer text is all that shows it, so the footer and the menu bar redraw once a second.
            let seconds = max(0, t).rounded(.down)
            if seconds != elapsed { elapsed = seconds }
            let isLive = t >= 0
            if isLive != live {
                live = isLive
                if isLive { announce("Recording"); announcedCount = nil; announcedSilentMic = false }
            }
            // The numbers the big countdown shows, as they change.
            if !isLive, countdownSetting > 0, -t > 0.9, announcedCount != Int((-t).rounded(.up)) {
                announcedCount = Int((-t).rounded(.up))
                announce("\(announcedCount ?? 0)")
            }
            // The red banner over the previews.
            if isLive, t >= 10, !announcedSilentMic, let m = unheardMics.first {
                announcedSilentMic = true
                announce("\(m.device), \(m.name), hasn't heard anything yet. Wrong mic, muted, or gain down?")
            }
            // Tenths, rounded up: what reads it flips at 0.9 and at whole seconds, so nothing shows differently.
            let left: Double? = isLive ? nil : (-t * 10).rounded(.up) / 10
            if left != countdown { countdown = left }
        } else {
            if elapsed != 0 { elapsed = 0 }
            if live { live = false }
            if countdown != nil { countdown = nil }
        }
        let session = controller.liveSession
        // Not when nothing can show them: previews off, or every window closed, minimised or covered.
        if previewsOn, let session, windowShowing { convertPreviews(session) }
        // New captures (scene change, restart, none): what the old ones heard says nothing about these.
        if heardSession !== session { heardSession = session; heard = [] }
        // Meters: fast, with a ~20 dB/s fall so peaks stay readable.
        if let peaks = session?.meterPeaks() {
            var m = meters
            for (k, v) in peaks { m[k] = max(v, (m[k] ?? -120) - 20.0 / 12) }
            for (k, v) in peaks where v > Self.heardLevel { heard.insert(k) }
            if m != meters { meters = m }
        } else if !meters.isEmpty { meters = [:] }
        if tick % 6 == 0 { updateUnheardMics() }
        // Health is cumulative-delta based: read it once a second.
        if tick % 12 == 0 {
            let missing = !missingPermissions.isEmpty
            if missing != permissionsMissing {
                permissionsMissing = missing
                // Allowed in System Settings with the sheet closed: the previews start without another click.
                if !missing, !recording { Task { await restartMonitoring() } }
            }
            // Whatever held the device may have let go (the catalog does not change when another app quits).
            if let at = monitorRetryAt, monitorError != nil, !recording, !busy, Date() >= at {
                monitorRetryAt = nil
                Task { await restartMonitoring() }
            }
            let h = session?.health()
            if h != nil || health != nil { health = h }
            // Skip the first second: a read just before t0 measures 0 fps and would drag the average down.
            if let h, h.elapsedSeconds > 1 {
                for v in h.video { fps[v.name] = fps[v.name].map { $0 * 0.5 + v.writtenFPS * 0.5 } ?? v.writtenFPS }
            }
            if !recording, !fps.isEmpty { fps = [:] }
            if !recording && anyTranscribing { refreshTakes() }
            if tick % 36 == 0 || diskFree == nil {
                let free = HealthMonitor.diskFree(project.map { URL(fileURLWithPath: $0.folder) } ?? library.root)
                if free != diskFree { diskFree = free }
            }
            if tick % 36 == 0 { poll() }
        }
    }

    // MARK: Devices and library, every 3 s

    /// Bumped whenever `takes` or `project` is assigned: a poll that read the library before that is out of date.
    @ObservationIgnored private var takesEpoch = 0
    @ObservationIgnored private var projectEpoch = 0
    @ObservationIgnored private var polling = false
    /// The takes the last poll read, and the epoch they were current at: the same rows again are not published.
    @ObservationIgnored private var polledTakes: (epoch: Int, data: Data)?

    /// Reads the connected devices (two capture discovery sessions and a display query), this project's takes and
    /// the current project off the main thread, then publishes what differs.
    private func poll() {
        guard !polling else { return }
        polling = true
        let library = library, projectID = project?.id, takesEpoch = takesEpoch, projectEpoch = projectEpoch
        Task.detached(priority: .utility) { [weak self] in
            let devices = SourceCatalog.all()
            let takes = projectID.flatMap { try? library.takes(project: $0) }
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
            let takesData = takes.flatMap { try? enc.encode($0) }
            let current = try? library.currentProject()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.polling = false
                let changed = devices.map(\.id) != self.catalog.map(\.id)
                self.setCatalog(devices)
                guard !self.recording else { return }
                // Rated, trashed or imported while this was reading: the list is already newer than what was read.
                if let takes, let takesData, self.takesEpoch == takesEpoch, !(self.polledTakes?.epoch == takesEpoch && self.polledTakes?.data == takesData) {
                    self.takes = takes
                    self.polledTakes = (self.takesEpoch, takesData)
                }
                // An agent switched project or edited the scene: follow it.
                if self.projectEpoch == projectEpoch, let p = current, p.id != self.project?.id || p.scene.fingerprint != self.scene.fingerprint {
                    self.reload(); self.clearFrames()
                    Task { await self.restartMonitoring() }
                }
                // A device came or went (or a display woke): monitor what is connected now. Record reuses the
                // monitoring captures, so a device plugged in after launch is only recorded if they follow.
                // Nothing happens when the scene resolves to the same devices as before.
                if changed { Task { await self.restartMonitoring() } }
            }
        }
    }

    /// Publishes the device list only when something the window shows about it changed.
    private func setCatalog(_ devices: [SourceInfo]) {
        func shown(_ list: [SourceInfo]) -> [String] { list.map { "\($0.kind.rawValue)|\($0.id)|\($0.name)|\($0.detail)|\($0.unavailable ?? "")|\($0.fingerprint.exactID ?? "")|\($0.fingerprint.vendorModel ?? "")" } }
        if shown(devices) != shown(catalog) { catalog = devices }
    }

    // MARK: Previews

    /// A window that could show the previews is on screen (not closed, minimised or fully covered).
    private var windowShowing: Bool {
        snapshotting || NSApp.windows.contains { $0.canBecomeMain && $0.occlusionState.contains(.visible) }
    }

    @ObservationIgnored private var converting = false
    /// Bumped when the frames are thrown away (another project): a conversion that was under way is dropped.
    @ObservationIgnored private var frameGeneration = 0
    private let previewQueue = DispatchQueue(label: "app.previews", qos: .userInitiated)

    private func clearFrames() { frames = [:]; frameGeneration += 1 }

    /// Turns each tile's newest frame into an image off the main thread. One round at a time: a tick that comes
    /// while the last round is still converting is skipped, where it used to hold up the window.
    private func convertPreviews(_ session: TakeSession) {
        guard !converting else { return }
        // Smaller previews when there are many tiles: each is converted 12 times a second.
        let width: CGFloat = scene.videos.count > 2 ? 960 : 1280
        let jobs = scene.videos.filter { !previewOff.contains($0.key) }.compactMap { v in session.latestFrame(v.name).map { (key: v.key, buffer: $0) } }
        guard !jobs.isEmpty else { return }
        converting = true
        let generation = frameGeneration
        let work = Unchecked((jobs: jobs, ci: ci))
        previewQueue.async { [weak self] in
            let done = Unchecked(work.value.jobs.compactMap { j in Self.image(j.buffer, maxWidth: width, work.value.ci).map { (key: j.key, image: $0) } })
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.converting = false
                    guard generation == self.frameGeneration else { return }
                    var f = self.frames
                    for d in done.value { f[d.key] = d.image }
                    self.frames = f
                }
            }
        }
    }

    private nonisolated static func image(_ pb: CVPixelBuffer, maxWidth: CGFloat, _ ci: CIContext) -> CGImage? {
        var img = CIImage(cvPixelBuffer: pb)
        let scale = min(1, maxWidth / img.extent.width)
        if scale < 1 { img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        return ci.createCGImage(img, from: img.extent)
    }

    func duration(_ s: Double) -> String {
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    var elapsedText: String {
        let t = Int(elapsed)
        return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
    }

    // MARK: Takes

    /// Sets the rating exactly (the G / B keys toggle instead).
    func setRating(_ t: TakeRecord, _ r: TakeRating?) {
        do { _ = try library.rate(take: t, r) } catch { fail(error, "rate") }
        refreshTakes()
    }

    func rate(_ t: TakeRecord, _ r: TakeRating?) {
        setRating(t, t.rating == r ? nil : r)
    }

    // MARK: Transcription

    /// Takes in this project with no transcript: never run, failed, or interrupted.
    var untranscribed: [TakeRecord] {
        takes.filter { t in
            if isRecording(t) { return false }
            guard let p = t.pipeline else { return true }
            return p == PipelineStatus.interrupted || p.hasPrefix(PipelineStatus.failedPrefix)
        }
    }

    var anyTranscribing: Bool { takes.contains { PipelineStatus.running.contains($0.pipeline ?? "") } }

    /// Queues takes (one at a time, in order) with the provider from Settings, or `provider`.
    func transcribe(_ ts: [TakeRecord], provider: String? = nil) {
        for t in ts where !PipelineStatus.running.contains(t.pipeline ?? "") && !isRecording(t) {
            controller.processInBackground(folder: t.folder, provider: provider)
        }
        refreshTakes()
    }

    /// Bumped when Settings change, so views showing "re-transcribe with <provider>" recompute.
    var settingsChanged = 0

    /// The provider new transcriptions use.
    var transcriptionProvider: String {
        _ = settingsChanged
        return library.transcriptionSettings.effectiveTranscription
    }

    /// Takes in this project that have a transcript, but from a different provider than the current one.
    var transcribedByOtherProvider: [TakeRecord] {
        let current = transcriptionProvider
        let by = project.flatMap { try? library.transcriptProviders(project: $0.id) } ?? [:]
        return takes.filter { t in
            guard let p = by[t.id] else { return false }
            return p != current && !PipelineStatus.running.contains(t.pipeline ?? "")
        }
    }

    func refreshTakes() {
        takes = project.flatMap { try? library.takes(project: $0.id) } ?? takes
    }

    /// The take in the list that is being recorded now: its files are open, so it can't be played, transcribed or
    /// trashed yet. (It can be rated: the rating is kept until the take is saved.)
    /// Being recorded right now, by this app or by `snatch record` (whose take shows up in the list as it records).
    /// Only takes indexed as "recording" read their take.json, so this stays cheap in view bodies.
    func isRecording(_ t: TakeRecord) -> Bool {
        guard t.status == "recording" else { return false }
        return recording || library.isBeingRecorded(URL(fileURLWithPath: t.folder))
    }

    func trash(_ t: TakeRecord) {
        guard !isRecording(t) else { message = String(format: "Take %03d is being recorded — stop first", t.number); lastProblems = []; return }
        // Fails on a volume that is gone or has no Trash: say so, the take is still there.
        do { _ = try library.trash(take: t) } catch { fail(error, "trash") }
        refreshTakes()
    }
}
