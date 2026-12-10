import Foundation
import SnatchCore

nonisolated(unsafe) var args = Array(CommandLine.arguments.dropFirst())

func flag(_ name: String) -> Bool {
    if let i = args.firstIndex(of: name) { args.remove(at: i); return true }
    return false
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("error: \(msg)\n".utf8)); exit(1)
}

/// A secret from standard input: one line when piped (`pbpaste | snatch config key openai --stdin`), else typed
/// at a prompt with echo off. Never an argument, which would sit in the shell history and in `ps`.
func readSecret(prompt: String) -> String {
    guard isatty(STDIN_FILENO) != 0 else { return readLine() ?? "" }
    FileHandle.standardError.write(Data(prompt.utf8))
    var old = termios()
    tcgetattr(STDIN_FILENO, &old)
    var quiet = old
    quiet.c_lflag &= ~tcflag_t(ECHO)
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &quiet)
    defer { tcsetattr(STDIN_FILENO, TCSAFLUSH, &old); FileHandle.standardError.write(Data("\n".utf8)) }
    return readLine() ?? ""
}

func require<T>(_ v: T?, _ msg: String) -> T { guard let v else { fail(msg) }; return v }

/// Runs a throwing step and turns its error into a message and exit 1. A bare `try` at the top level traps
/// ("Error raised at top level", exit 133, a crash report) instead.
func attempt<T>(_ f: () throws -> T) -> T { do { return try f() } catch { fail("\(error)") } }
func attemptAsync<T>(_ f: () async throws -> T) async -> T { do { return try await f() } catch { fail("\(error)") } }

/// With --json or --status-json, stdout carries only JSON; lines for people go to stderr.
nonisolated(unsafe) var machineOutput = false
func say(_ s: String) {
    if machineOutput { FileHandle.standardError.write(Data((s + "\n").utf8)) } else { print(s) }
}

/// Exit status for commands that did their job but have something to report (a take saved with problems,
/// some items of a batch failed).
nonisolated(unsafe) var exitStatus: Int32 = 0

let sceneOptions = ["--display", "--camera", "--mic", "--screen-fps", "--screen-size", "--screen-long-edge", "--screen-codec", "--screen-mbps",
                    "--camera-mbps", "--camera-codec", "--screen-name", "--camera-name", "--mic-name", "--audio-in"]
let sceneFlags = ["--system", "--no-system", "--screen-8bit", "--screen-10bit"]

/// Checks the arguments of a command before it does anything: every `-x` must be one it knows, every option must
/// have a value, and there may be at most `positionals` other words. Nothing is consumed. Without this a typo
/// (`--sytem`) or `--help` is silently ignored and the command runs anyway.
func allow(_ command: String, flags: [String] = [], options: [String] = [], scene: Bool = false, positionals: Int = 0) {
    let flags = flags + (scene ? sceneFlags : []), options = options + (scene ? sceneOptions : [])
    var i = 0, words: [String] = []
    while i < args.count {
        let a = args[i]
        if a == "-h" || a == "--help" { print(usage); exit(0) }
        if options.contains(a) {
            guard i + 1 < args.count, !flags.contains(args[i + 1]), !options.contains(args[i + 1]) else { fail("\(a) needs a value") }
            i += 2
        } else if flags.contains(a) {
            i += 1
        } else if a.hasPrefix("-"), a.count > 1, Double(a) == nil {
            fail("unknown option \(a) for `snatch \(command)` (run `snatch --help`)")
        } else {
            words.append(a); i += 1
        }
    }
    if words.count > positionals {
        fail("unexpected argument \"\(words[positionals])\" for `snatch \(command)` (quote names that contain spaces)")
    }
}

/// `--seconds N`: a positive number, or the command fails. A value that does not parse must never mean "no limit":
/// an unattended script would record until the disk is full.
func secondsOption() -> Double? {
    guard let raw = option("--seconds") else { return nil }
    guard let v = Double(raw), v.isFinite, v > 0, v <= 7 * 86_400 else { fail("--seconds needs a positive number of seconds, got \"\(raw)\"") }
    return v
}

/// Stop requests for a running take: Ctrl-C, `kill` (SIGTERM), the terminal closing (SIGHUP), the `--seconds`
/// timer, or stdout going away. Installed before the devices open, so a signal during the start is kept and
/// stops the take as soon as it has started, rather than killing the process with the take half-made.
enum StopSignals {
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []
    nonisolated(unsafe) private static var continuation: AsyncStream<Void>.Continuation?
    static let stream = AsyncStream<Void> { continuation = $0 }
    static let signals = [SIGINT, SIGTERM, SIGHUP]

    static func install() {
        _ = stream
        // A reader that exits (`snatch record --status-json | head`) must not kill the recorder mid-write.
        signal(SIGPIPE, SIG_IGN)
        for s in signals {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            src.setEventHandler { continuation?.yield() }
            src.resume()
            sources.append(src)
        }
    }

    static func request() { continuation?.yield() }

    /// Back to the defaults once the take is safe: Ctrl-C then interrupts what follows (transcription).
    static func restore() {
        sources.forEach { $0.cancel() }
        sources = []
        for s in signals { signal(s, SIG_DFL) }
    }
}

/// A folder that already holds a take (or its files). Recording into it would delete them.
func holdsATake(_ dir: URL) -> String? {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.first { $0 == "take.json" || ["mov", "wav"].contains(($0 as NSString).pathExtension.lowercased()) }
}

/// Moves a take's files (take.json, movies, WAVs and the hidden files a take keeps) to the Trash, leaving anything else.
func trashTakeFiles(in dir: URL) throws {
    let fm = FileManager.default
    for name in try fm.contentsOfDirectory(atPath: dir.path) where isTakeFile(name) {
        try fm.trashItem(at: dir.appendingPathComponent(name), resultingItemURL: nil)
    }
}

func isTakeFile(_ name: String) -> Bool {
    ["take.json", "transcript.json", "transcript.txt", "summary.md", "segments.json", ".recovery.json", ".recovery.lock"].contains(name)
        || ["mov", "wav"].contains((name as NSString).pathExtension.lowercased())
}

func printJSON<T: Encodable>(_ v: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    enc.dateEncodingStrategy = .iso8601
    print(String(decoding: try! enc.encode(v), as: UTF8.self))
}

/// Applies source/encoding flags to a scene (see `Scene.apply`). Returns true if any flag was given.
@discardableResult
func applySceneOptions(_ scene: inout Scene) -> Bool {
    var o: [String: Any] = [:]
    for (flagName, key) in [("--display", "display"), ("--camera", "camera"), ("--mic", "mic"), ("--screen-fps", "screen_fps"),
                            ("--screen-size", "screen_size"), ("--screen-long-edge", "screen_long_edge"), ("--screen-codec", "screen_codec"), ("--screen-mbps", "screen_mbps"), ("--camera-mbps", "camera_mbps"),
                            ("--camera-codec", "camera_codec"), ("--screen-name", "screen_name"), ("--camera-name", "camera_name"),
                            ("--mic-name", "mic_name")] {
        if let v = option(flagName) { o[key] = v }
    }
    if flag("--system") { o["system_audio"] = true }
    if flag("--no-system") { o["system_audio"] = false }
    if flag("--screen-8bit") { o["screen_bit_depth"] = 8 }
    if flag("--screen-10bit") { o["screen_bit_depth"] = 10 }
    var routes: [String: [String]] = [:]
    while let r = option("--audio-in") {
        let parts = r.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { fail("--audio-in VIDEO=AUDIO,AUDIO (e.g. \"SCREEN=MIC\")") }
        routes[parts[0]] = parts[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    if !routes.isEmpty { o["audio_in_video"] = routes }
    guard !o.isEmpty else { return false }
    do { try scene.apply(o) } catch { fail("\(error)") }
    return true
}

func describe(_ scene: Scene) -> String {
    var lines: [String] = []
    for o in scene.outputs {
        switch o.kind {
        case .display:
            let size = o.size.map { "\($0[0])×\($0[1])" } ?? (o.maxLongEdge.map { "long edge ≤\($0)" } ?? "native")
            let rate = o.isProRes ? "" : ", \(o.bitrate / 1_000_000) Mb/s"
            lines.append("  \(o.name).mov  ← \(o.source.name)  \(size) @ \(o.fps) fps, \(o.codec.rawValue)\(rate)\(o.tenBit ? " 10-bit" : "")")
        case .camera:
            lines.append("  \(o.name).mov  ← \(o.source.name)  \(o.codec.rawValue)\(o.isProRes ? "" : ", \(o.bitrate / 1_000_000) Mb/s")")
        case .microphone: lines.append("  \(o.name).wav  ← \(o.source.name)")
        case .systemAudio: lines.append("  \(o.name).wav  ← system audio")
        }
        if o.isVideo {
            let names = o.audio.compactMap { scene[$0]?.name }
            lines.append("      audio in file: " + (names.isEmpty ? "none (silent)" : names.joined(separator: " + ")))
        }
    }
    if scene.encoderLoad > 0 {
        lines.append(String(format: "  encoder load ≈ %.0f%%%@", scene.encoderLoad * 100, scene.encoderLoad >= 1 ? "  ⚠ over what this Mac keeps up with; lower a display to 2560 (--screen-long-edge)" : ""))
    }
    if !scene.isEmpty {
        lines.append("  ≈ \(Scene.formatBytes(scene.estimatedBytes(seconds: 600))) per 10 min (\(Scene.formatBytes(scene.estimatedBytes(seconds: 3600))) per hour)")
    }
    return lines.isEmpty ? "  (no sources)" : lines.joined(separator: "\n")
}

/// Waits for a stop request or until `seconds` after `from` (the take's frame zero, so the take is `seconds`
/// long, not that minus the lead), printing a live status line each second.
func waitWhileRecording(seconds: Double?, from: Date? = nil, statusJSON: Bool, health: @escaping @Sendable () -> TakeHealth?) async {
    if let seconds {
        let wait = max(0, (from ?? Date()).addingTimeInterval(seconds).timeIntervalSinceNow)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { StopSignals.request() }
    }
    let tty = isatty(STDOUT_FILENO) != 0 && !machineOutput
    let statusTask = Task {
        let enc = JSONEncoder()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { break }
            guard let h = health() else { continue }
            if statusJSON { print(String(decoding: try! enc.encode(h), as: UTF8.self)) }
            else {
                let line = statusLine(h)
                if tty { print("\r\u{1B}[2K" + line, terminator: "") }
                else if Int(h.elapsedSeconds) % 5 == 0 || !h.warnings.isEmpty { say(line) }
            }
            // Whoever was reading stdout has gone: end the take properly instead of recording to nobody.
            if fflush(stdout) != 0 { StopSignals.request(); break }
        }
    }
    for await _ in StopSignals.stream { break }
    statusTask.cancel()
    if tty { print("") }
}

func statusLine(_ h: TakeHealth) -> String {
    let t = String(format: "%02d:%02d", Int(h.elapsedSeconds) / 60, Int(h.elapsedSeconds) % 60)
    var parts = ["● \(t)"]
    for v in h.video { parts.append(String(format: "%@ %.0f→%.0ffps q%d", v.name, v.deliveredFPS, v.writtenFPS, v.encoderBacklog)) }
    for a in h.audio { parts.append(String(format: "%@ %.0fdB", a.name, a.peakDBFS.max() ?? -120)) }
    if let m = h.diskMinutesLeft { parts.append(String(format: "disk %dh%02dm", Int(m) / 60, Int(m) % 60)) }
    return parts.joined(separator: "  ") + (h.warnings.isEmpty ? "" : "  ⚠ " + h.warnings.joined(separator: " | "))
}

func printReport(_ r: TakeReport, json: Bool) {
    if json { printJSON(r) }
    say(r.problems.isEmpty ? "✓ no problems detected" : "✗ problems:\n  " + r.problems.joined(separator: "\n  "))
    if !r.problems.isEmpty { exitStatus = 3 }
}

func formatTake(_ t: TakeRecord) -> String {
    let df = DateFormatter(); df.dateFormat = "MMM d HH:mm"
    let rating = t.rating == .good ? "✓" : t.rating == .bad ? "✗" : "·"
    let dur = t.durationSeconds.map { String(format: "%d:%02d", Int($0) / 60, Int($0) % 60) } ?? "–"
    let status = t.status == "complete" ? "" : "  [\(t.status)]"
    let probs = t.problems > 0 ? "  ⚠\(t.problems)" : ""
    return String(format: "%@ %03d  %@  %6@  %@%@%@", rating, t.number, t.startedAt.map(df.string) ?? "?", dur,
                  t.files.joined(separator: ", "), status, probs) + (t.note.map { "  — \($0)" } ?? "")
}
