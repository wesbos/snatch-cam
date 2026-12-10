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
            let size = o.size.map { "\($0[0])×\($0[1])" } ?? (o.maxLongEdge.map { "≤\($0) wide" } ?? "native")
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

/// Waits for Ctrl-C or `seconds`, printing a live status line each second.
func waitWhileRecording(seconds: Double?, statusJSON: Bool, health: @escaping @Sendable () -> TakeHealth?) async {
    signal(SIGINT, SIG_IGN)
    let stopped = AsyncStream<Void> { cont in
        let src = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        src.setEventHandler { cont.yield() }
        src.resume()
        if let seconds { DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { cont.yield() } }
        cont.onTermination = { _ in src.cancel() }
    }
    let tty = isatty(STDOUT_FILENO) != 0
    let statusTask = Task {
        let enc = JSONEncoder()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { break }
            guard let h = health() else { continue }
            if statusJSON { print(String(decoding: try! enc.encode(h), as: UTF8.self)); continue }
            let line = statusLine(h)
            if tty { print("\r\u{1B}[2K" + line, terminator: ""); fflush(stdout) }
            else if Int(h.elapsedSeconds) % 5 == 0 || !h.warnings.isEmpty { print(line) }
        }
    }
    for await _ in stopped { break }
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
    print(r.problems.isEmpty ? "✓ no problems detected" : "✗ problems:\n  " + r.problems.joined(separator: "\n  "))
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
