import Foundation

/// Model Context Protocol server: every engine feature as a tool, so Claude (or any agent) can set up, record,
/// check and triage takes. Transport here is stdio (newline-delimited JSON-RPC 2.0); the tool table is
/// transport-independent, and the app serves the same tools over HTTP (MCPHTTPServer).
struct MCPImage { var data: Data }

public final class MCPServer: @unchecked Sendable {
    let controller: SnatchController
    var library: Library { controller.library }
    private let out = FileHandle.standardOutput
    private let writeLock = NSLock()
    /// Requests run concurrently (one task per HTTP request or stdin line), so what they share is behind a lock.
    private struct State {
        var autoStop: Task<Void, Never>?
        /// Cancellable tool calls in flight, by request id, for notifications/cancelled.
        var running: [String: Task<Reply, Never>] = [:]
    }
    private struct Reply: @unchecked Sendable { var result: Any }
    private let state = Locked(State())
    /// Built once in init and only read afterwards (it was a lazy var, whose first use is not thread-safe).
    private var tools: [Tool] = []

    public init(controller: SnatchController) {
        self.controller = controller
        tools = makeTools()
    }

    struct Tool {
        let name: String
        let description: String
        let properties: [String: [String: Any]]
        var required: [String] = []
        /// Long and safe to abandon half-way (transcription): notifications/cancelled stops it. Starting or stopping a take is not.
        var cancellable = false
        let run: ([String: Any]) async throws -> Any
    }

    // MARK: Transport

    public func run() async {
        // Finish anything a crash left behind, without making the client wait for its `initialize` reply while
        // gigabytes are copied.
        let recovery = Task { [controller] in _ = await controller.recoverAll() }
        await withDiscardingTaskGroup { group in
            do {
                for try await line in FileHandle.standardInput.bytes.lines where !line.allSatisfy(\.isWhitespace) {
                    // One task per request: get_status and stop_recording must get through while a transcription runs.
                    group.addTask { if let reply = await self.handle(data: Data(line.utf8)) { self.send(reply) } }
                }
            } catch {
                FileHandle.standardError.write(Data("mcp: stdin error \(error)\n".utf8))
            }
            // stdin closed: never leave a take running without anyone to stop it (before waiting for slow requests).
            if controller.isRecording, let s = try? await controller.stop() { controller.processInBackground(folder: s.folder) }
        }
        await recovery.value
        await controller.waitForBackgroundWork()
    }

    private func send(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        writeLock.withLock { out.write(data) }
    }

    static func rpcError(id: Any?, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    /// Newest first. `initialize` answers with the client's version when it is one of these, else with the newest.
    static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// Handles one message as it came off the wire. Bytes that are not JSON, and batches (not part of MCP since
    /// 2025-06-18), get a JSON-RPC error instead of silence, so the client is not left waiting.
    public func handle(data: Data) async -> [String: Any]? {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return Self.rpcError(id: nil, -32700, "parse error: not JSON") }
        guard let msg = json as? [String: Any] else {
            return Self.rpcError(id: nil, -32600, json is [Any] ? "batch requests are not supported: send one message at a time" : "invalid request: not an object")
        }
        return await handle(msg)
    }

    /// Handles one JSON-RPC message; returns the response, or nil for notifications.
    public func handle(_ msg: [String: Any]) async -> [String: Any]? {
        let id = msg["id"]
        let params = msg["params"] as? [String: Any] ?? [:]
        guard let method = msg["method"] as? String else {
            // A response to something we never asked is dropped; anything else with an id is told why.
            return id == nil || msg["result"] != nil || msg["error"] != nil ? nil : Self.rpcError(id: id, -32600, "invalid request: no method")
        }
        if method == "notifications/cancelled", let rid = params["requestId"] { state.value.running["\(rid)"]?.cancel() }
        guard let id else { return nil }  // notification (e.g. notifications/initialized)
        func ok(_ result: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
        func err(_ code: Int, _ message: String) -> [String: Any] { Self.rpcError(id: id, code, message) }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            return ok([
                "protocolVersion": Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "snatch-cam", "version": "0.1.0"],
                "instructions": """
                Multi-source recorder (screens, cameras, mics, system audio) organised into projects and takes. \
                Typical flow: list_sources → (create_project or switch_project) → update_scene → start_recording → \
                get_status while it runs → stop_recording → check `problems` → rate_take. Files land in the project's \
                takes folder, all sharing one clock and start timecode. Trashing only moves to the macOS Trash.
                """,
            ])
        case "ping":
            return ok([:] as [String: Any])
        case "tools/list":
            return ok(["tools": tools.map { t in
                ["name": t.name, "description": t.description,
                 "inputSchema": ["type": "object", "properties": t.properties, "required": t.required] as [String: Any]] as [String: Any]
            }])
        case "tools/call":
            guard let name = params["name"] as? String, let tool = tools.first(where: { $0.name == name }) else {
                return err(-32602, "unknown tool \(params["name"] ?? "")")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            if let missing = tool.required.first(where: { arguments[$0] == nil || arguments[$0] is NSNull }) {
                return err(-32602, "\(name): missing required argument \"\(missing)\"")
            }
            guard tool.cancellable else { return ok(await call(tool, arguments)) }
            // Its own task, so notifications/cancelled (another request) can reach it.
            let key = "\(id)"
            let work = Task { Reply(result: await self.call(tool, arguments)) }
            state.mutate { $0.running[key] = work }
            defer { state.mutate { $0.running[key] = nil } }
            return ok(await work.value.result)
        default:
            return err(-32601, "method not found: \(method)")
        }
    }

    /// Runs a tool and wraps what it returns (or throws) as an MCP tool result.
    private func call(_ tool: Tool, _ arguments: [String: Any]) async -> [String: Any] {
        do {
            let result = try await tool.run(arguments)
            if let img = result as? MCPImage {
                return ["content": [["type": "image", "data": img.data.base64EncodedString(), "mimeType": "image/jpeg"]], "isError": false]
            }
            let json = try Self.jsonString(result)
            var r: [String: Any] = ["content": [["type": "text", "text": json]], "isError": false]
            if let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] { r["structuredContent"] = obj }
            return r
        } catch {
            return ["content": [["type": "text", "text": "\(error)"]], "isError": true]
        }
    }

    static func jsonString(_ v: Any) throws -> String {
        if let e = v as? any Encodable {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            enc.dateEncodingStrategy = .iso8601
            return String(decoding: try enc.encode(e), as: UTF8.self)
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    // MARK: Tools

    private func project(_ a: [String: Any]) throws -> Project {
        if let q = a["project"] as? String {
            guard let p = try library.findProject(q) else { throw SnatchError.notFound("project \"\(q)\"") }
            return p
        }
        guard let p = try library.currentProject() else { throw SnatchError.notFound("no current project; call create_project first") }
        return p
    }

    private func take(_ a: [String: Any]) throws -> TakeRecord {
        let p = try project(a)
        guard let n = try Arg.int(a["take"], "take", 1...999_999) else {
            throw SnatchError.capture("take number required")
        }
        guard let t = try library.take(number: n, project: p.id) else { throw SnatchError.notFound("take \(n) in \(p.name)") }
        return t
    }

    /// What an agent may set the custom endpoint to. Every later take's audio, and the stored custom key as a bearer
    /// token, go to this URL, so a prompt-injected agent must not be able to point it at a host of its choosing:
    /// over MCP only a server on this Mac is accepted. Any other host is typed by the user (Settings or the CLI).
    static func loopbackBaseURL(_ u: String) throws -> String {
        // Checked both as components and as the URL the provider builds, so a parser difference can't hide the host.
        guard let c = URLComponents(string: u), let host = URL(string: u + "/audio/transcriptions")?.host?.lowercased(),
              ["http", "https"].contains(c.scheme?.lowercased() ?? ""), c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              ["localhost", "127.0.0.1", "::1"].contains(host), c.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) == host else {
            throw SnatchError.permission("custom_base_url can only point at a server on this Mac over MCP (http://localhost:PORT/v1). Recordings and the API key are sent there, so the user sets any other host in Snatch Cam's Settings (Providers › Custom) or with `snatch config custom-url`.")
        }
        return u
    }

    /// A project folder an agent asked for. It gets takes/ and project.json written into it, so it must be a new
    /// or empty folder, or one that already holds a project: not ~/Documents or any other folder that has a life of its own.
    static func agentProjectFolder(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else { throw SnatchError.capture("folder must be an absolute path, got \"\(path)\"") }
        let dir = URL(fileURLWithPath: path).standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir) else { return dir }
        guard isDir.boolValue else { throw SnatchError.capture("\(dir.path) is a file, not a folder") }
        let names = try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != ".DS_Store" }
        guard names.isEmpty || names.contains("project.json") else {
            throw SnatchError.permission("\(dir.path) already has other files in it. Use a new or empty folder, or one that already holds a Snatch Cam project; the user can pick any folder in the app or with `snatch project new NAME --folder PATH`.")
        }
        return dir
    }

    struct ProjectSummary: Encodable { var name: String; var folder: String; var current: Bool; var takes: Int; var scene: Scene }

    private static let sourcesProp: [String: Any] = ["description": "A device name, a list of device names, or \"none\".",
                                                     "anyOf": [["type": "string"], ["type": "array", "items": ["type": "string"]]]]
    private static let projectProp: [String: Any] = ["type": "string", "description": "Project name or unique prefix. Default: the current project."]
    private static let takeProp: [String: Any] = ["type": "integer", "description": "Take number within the project (e.g. 7 for take 007)."]

    private func makeTools() -> [Tool] { [
        Tool(name: "list_sources", description: "Lists connected displays, cameras, microphones and system audio, with the names to use in update_scene.",
             properties: [:]) { _ in SourceCatalog.all() },

        Tool(name: "list_projects", description: "Lists projects (most recently used first) with their scenes and take counts.",
             properties: [:]) { [unowned self] _ in
            let current = try library.currentProject()?.id
            return try library.projects().map { ProjectSummary(name: $0.name, folder: $0.folder, current: $0.id == current,
                                                               takes: try library.takes(project: $0.id).count, scene: $0.scene) }
        },

        Tool(name: "create_project", description: "Creates a project folder (default ~/Movies/Snatch Cam/NAME) and makes it current. It starts with the current project's scene. A folder that already holds a project (it has a project.json) is added back with its own scene and takes instead.",
             properties: ["name": ["type": "string", "description": "Also the folder name: no / and no leading dot."],
                          "folder": ["type": "string", "description": "Optional absolute folder path: a new or empty folder, or one that already holds a project."]],
             required: ["name"]) { [unowned self] a in
            try library.createProject(name: a["name"] as? String ?? "", folder: try (a["folder"] as? String).map(Self.agentProjectFolder))
        },

        Tool(name: "switch_project", description: "Makes a project current. Accepts a unique prefix or substring of the name.",
             properties: ["name": ["type": "string"]], required: ["name"]) { [unowned self] a in
            guard !controller.isRecording else { throw SnatchError.capture("stop recording first") }
            let q = a["name"] as? String ?? ""
            guard let p = try library.findProject(q) else { throw SnatchError.notFound("no single project matches \"\(q)\"") }
            try library.setCurrent(p.id)
            return p
        },

        Tool(name: "get_scene", description: "The project's sources and encoding settings, how each source matches a connected device now, and the estimated size of 10 minutes of recording vs free disk space.",
             properties: ["project": Self.projectProp]) { [unowned self] a in
            let p = try project(a)
            struct Out: Encodable {
                var project: String; var scene: Scene; var devices: [Scene.Resolution]?; var problem: String?
                var estimatedBytesPer10Minutes: Int64; var diskFreeBytes: Int64?
            }
            let est = Int64(p.scene.estimatedBytes(seconds: 600))
            let free = HealthMonitor.diskFree(URL(fileURLWithPath: p.folder))
            do {
                let (_, res) = try p.scene.makeConfig(folder: URL(fileURLWithPath: "/tmp"))
                return Out(project: p.name, scene: p.scene, devices: res, estimatedBytesPer10Minutes: est, diskFreeBytes: free)
            } catch { return Out(project: p.name, scene: p.scene, problem: "\(error)", estimatedBytesPer10Minutes: est, diskFreeBytes: free) }
        },

        Tool(name: "update_scene",
             description: """
                Changes the project's outputs/settings. display, camera and mic each take a device name from list_sources \
                (substring ok), a list of names to record several (e.g. two displays), or "none"; the list replaces that \
                kind's devices, keeping settings of devices still listed. Each output is written to its own file, named \
                SCREEN, SCREEN 2, TALKING HEAD, CAMERA 2, MIC, SYSTEM… (see get_scene). New audio is embedded in every \
                movie; change that with audio_in_video. Saved with the project; devices are re-found by fingerprint later.
                """,
             properties: [
                "project": Self.projectProp,
                "display": Self.sourcesProp, "camera": Self.sourcesProp, "mic": Self.sourcesProp,
                "audio_in_video": ["type": "object", "description": "Which audio is embedded (in sync) in each movie: {\"TALKING HEAD\": [\"MIC\", \"SYSTEM\"], \"SCREEN\": []}. Keys are video output names, values audio output names; [] makes a silent movie.",
                                   "additionalProperties": ["type": "array", "items": ["type": "string"]]],
                "system_audio": ["type": "boolean"],
                "screen_fps": ["type": "integer", "description": "Default 30."],
                "screen_size": ["type": "string", "description": "WxH, \"auto\" (≤3840 wide, default) or \"native\"."],
                "screen_long_edge": ["type": "integer", "description": "Longest side of every display's recording (e.g. 2560); 0 = native."],
                "screen_codec": ["type": "string", "enum": ["hevc", "h264", "proresProxy", "proresLT"]],
                "screen_mbps": ["type": "integer"], "camera_mbps": ["type": "integer"],
                "screen_bit_depth": ["type": "integer", "enum": [8, 10]],
                "camera_codec": ["type": "string", "enum": ["hevc", "h264", "proresProxy", "proresLT"]],
                "screen_name": ["type": "string", "description": "Renames the first display's output (default SCREEN)."],
                "camera_name": ["type": "string", "description": "Renames the first camera's output (default TALKING HEAD)."],
                "mic_name": ["type": "string", "description": "Renames the first mic's output (default MIC)."],
             ]) { [unowned self] a in
            guard !controller.isRecording else { throw SnatchError.capture("stop recording first") }
            var p = try project(a)
            var changes = a; changes.removeValue(forKey: "project")
            try p.scene.apply(changes)
            try library.updateScene(p.scene, project: p.id)
            return p.scene
        },

        Tool(name: "start_recording",
             description: "Starts a take with the project's scene. Returns once every source is delivering and files are open (~1–3 s). Set max_seconds as a safety stop.",
             properties: ["project": Self.projectProp, "max_seconds": ["type": "number", "description": "Stop automatically after this long (1 s to 24 h)."]]) { [unowned self] a in
            // Checked before anything starts: a negative value used to stop the take at once, a huge one trapped.
            let max = try Arg.double(a["max_seconds"], "max_seconds", 1...86_400)
            let started = try await controller.start(projectName: a["project"] as? String)
            if let max {
                // The timer belongs to this take, known by its folder: take numbers repeat across projects. If the take
                // ended some other way (the window's Stop, a crash recovery), whatever is recording when the timer
                // fires is a different folder and is left alone, so a timer can never outlive its take's effect.
                let folder = started.folder
                // Counted from frame zero, which is a moment after start returns (the lead time), as `snatch record
                // --seconds` does: counted from here, a 12 s take came out 11.8 s long.
                let wait = max + Swift.max(0, started.startsAt?.timeIntervalSinceNow ?? 0)
                let timer = Task { [controller] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard !Task.isCancelled, let s = try? await controller.stop(ifFolder: folder) else { return }
                    controller.processInBackground(folder: s.folder)
                }
                state.mutate { $0.autoStop?.cancel(); $0.autoStop = timer }
            }
            return started
        },

        Tool(name: "stop_recording", description: "Stops the take, finalizes every file and returns the report (durations, drift, problems).",
             properties: [:]) { [unowned self] _ in
            state.mutate { $0.autoStop?.cancel(); $0.autoStop = nil }
            let s = try await controller.stop()
            controller.processInBackground(folder: s.folder)
            return s
        },

        Tool(name: "add_marker", description: "Flags the current moment of the running take (e.g. \"retake from here\"). Saved in take.json.",
             properties: ["label": ["type": "string"]]) { [unowned self] a in
            try controller.addMarker(a["label"] as? String)
        },

        Tool(name: "get_status",
             description: "Whether a take is running and its live health: per-source fps and encoder backlog, audio peaks, disk time left, and warnings.",
             properties: [:]) { [unowned self] _ in controller.status() },

        Tool(name: "list_takes", description: "Takes in a project with number, time, duration, rating, note and problem count.",
             properties: ["project": Self.projectProp, "rating": ["type": "string", "enum": ["good", "bad", "unrated"]]]) { [unowned self] a in
            let all = try library.takes(project: try project(a).id)
            switch a["rating"] as? String {
            case "good": return all.filter { $0.rating == .good }
            case "bad": return all.filter { $0.rating == .bad }
            case "unrated": return all.filter { $0.rating == nil }
            default: return all
            }
        },

        Tool(name: "get_take", description: "A take's full manifest: files, sources, start timecode, health report and problems.",
             properties: ["project": Self.projectProp, "take": Self.takeProp], required: ["take"]) { [unowned self] a in
            let t = try take(a)
            return try TakeManifest.load(URL(fileURLWithPath: t.folder))
        },

        Tool(name: "rate_take", description: "Marks a take good or bad (or clear), with an optional note. Stored in take.json too.",
             properties: ["project": Self.projectProp, "take": Self.takeProp,
                          "rating": ["type": "string", "enum": ["good", "bad", "clear"]], "note": ["type": "string"]],
             required: ["take", "rating"]) { [unowned self] a in
            let r = a["rating"] as? String ?? ""
            let rating: TakeRating? = r == "clear" ? nil : TakeRating(rawValue: r)
            guard r == "clear" || rating != nil else { throw SnatchError.capture("rating: good, bad or clear") }
            return try library.rate(take: try take(a), rating, note: a["note"] as? String)
        },

        Tool(name: "trash_take", description: "Moves a take's folder to the macOS Trash (recoverable) and removes it from the list. Only when the user asked to delete this take: confirm the take number with them first, then pass confirm: true.",
             properties: ["project": Self.projectProp, "take": Self.takeProp,
                          "confirm": ["type": "boolean", "description": "Must be true: the user confirmed deleting this take."]],
             required: ["take", "confirm"]) { [unowned self] a in
            guard a["confirm"] as? Bool == true else { throw SnatchError.capture("not deleted: pass confirm: true after the user confirms") }
            let t = try take(a)
            if controller.status().folder == t.folder { throw SnatchError.capture("that take is recording") }
            let url = try library.trash(take: t)
            return ["trashed": t.folder, "trashLocation": url?.path ?? ""]
        },

        Tool(name: "rescan_project", description: "Rebuilds the project's take list from the take.json files on disk (after moving, renaming or copying folders by hand). `skipped` lists folders that were left out and why.",
             properties: ["project": Self.projectProp]) { [unowned self] a in
            try library.rescan(project: try project(a))
        },

        Tool(name: "transcribe_take",
             description: "(Re)runs transcription + summary for a take. Runs automatically after each take; use this to retry or switch provider. Waits until done.",
             properties: ["project": Self.projectProp, "take": Self.takeProp,
                          "provider": ["type": "string", "enum": Providers.transcription.map(\.id), "description": "Default: the provider chosen in Settings (see get_transcription_settings)."]],
             required: ["take"], cancellable: true) { [unowned self] a in
            try await controller.pipeline.process(try take(a), provider: a["provider"] as? String)
        },

        Tool(name: "transcribe_takes",
             description: "Queues transcription + summary for several takes of a project, one at a time in the background: those without a transcript (default), or all of them (e.g. after switching provider). Returns the queued take numbers; follow progress with list_takes (pipeline field).",
             properties: ["project": Self.projectProp,
                          "which": ["type": "string", "enum": ["missing", "all"]],
                          "provider": ["type": "string", "enum": Providers.transcription.map(\.id)]]) { [unowned self] a in
            let p = try project(a)
            let done = try library.transcriptProviders(project: p.id)
            let all = (a["which"] as? String) == "all"
            let takes = try library.takes(project: p.id).filter {
                !PipelineStatus.running.contains($0.pipeline ?? "") && (all || (done[$0.id] == nil && $0.pipeline != PipelineStatus.noSpeech))
            }
            for t in takes { controller.processInBackground(folder: t.folder, provider: a["provider"] as? String) }
            struct Out: Encodable { var queued: [Int] }
            return Out(queued: takes.map(\.number))
        },

        Tool(name: "get_transcription_settings",
             description: "Transcription and summary providers: which is chosen (null = automatic), which will actually be used, models, the custom endpoint, and which providers have a key. Keys themselves are never returned.",
             properties: [:]) { [unowned self] _ in
            let s = library.transcriptionSettings
            struct P: Encodable { var id: String; var name: String; var transcription: Bool; var summary: Bool; var hasKey: Bool
                                  var transcriptionModel: String?; var summaryModel: String? }
            struct Out: Encodable { var settings: TranscriptionSettings; var transcribesWith: String; var summarizesWith: String; var providers: [P] }
            return Out(settings: s, transcribesWith: s.effectiveTranscription, summarizesWith: s.effectiveSummary,
                       providers: Providers.all.map { P(id: $0.id, name: $0.name, transcription: $0.capabilities.contains(.transcription),
                                                        summary: $0.capabilities.contains(.summary), hasKey: !$0.needsKey || Credentials.hasKey($0.id),
                                                        transcriptionModel: s.transcriptionModel($0.id), summaryModel: s.summaryModel($0.id)) })
        },

        Tool(name: "update_transcription_settings",
             description: "Choose the transcription and/or summary provider (\"auto\" = first provider with a key, else Apple on-device), or a provider's model. custom_base_url (the OpenAI-compatible server) can only be set to a server on this Mac (http://localhost:PORT/v1) or cleared with \"\"; any other host, and every API key, is set by the user in the app's Settings, not here.",
             properties: ["transcription": ["type": "string", "enum": ["auto"] + Providers.transcription.map(\.id)],
                          "summary": ["type": "string", "enum": ["auto"] + Providers.summary.map(\.id)],
                          "model": ["type": "object", "description": "{\"provider\": \"openai\", \"transcription\": \"whisper-1\", \"summary\": \"gpt-5-mini\"}; empty string resets to the default."],
                          "language": ["type": "string", "description": "Spoken language as a code (\"en\", \"fr\"), \"auto\" to let the provider detect it, or \"\" for this Mac's language."],
                          "custom_base_url": ["type": "string", "description": "http://localhost:PORT/v1 only; \"\" clears it."]]) { [unowned self] a in
            var s = library.transcriptionSettings
            // A known provider without the capability (transcription: anthropic) would make every take fail later.
            for (key, cap, list) in [("transcription", ProviderInfo.Capability.transcription, Providers.transcription), ("summary", .summary, Providers.summary)] {
                guard let t = a[key] as? String else { continue }
                guard t == "auto" || Providers.info(t)?.capabilities.contains(cap) == true else {
                    throw SnatchError.notFound("\(key) provider \"\(t)\" (auto, \(list.map(\.id).joined(separator: ", ")))")
                }
                if cap == .summary { s.summary = t == "auto" ? nil : t } else { s.transcription = t == "auto" ? nil : t }
            }
            if let m = a["model"] as? [String: Any], let id = m["provider"] as? String {
                guard Providers.info(id) != nil else { throw SnatchError.notFound("provider \(id)") }
                if let v = m["transcription"] as? String { s.models[id] = v.isEmpty ? nil : v }
                if let v = m["summary"] as? String { s.summaryModels[id] = v.isEmpty ? nil : v }
            }
            if let l = a["language"] as? String { s.language = l.isEmpty ? nil : l }
            if let u = a["custom_base_url"] as? String, u != s.customBaseURL ?? "" { s.customBaseURL = u.isEmpty ? nil : try Self.loopbackBaseURL(u) }
            try library.saveTranscriptionSettings(s)
            return s
        },

        Tool(name: "get_transcript", description: "A take's transcript text, title and segments (attempts, flubs, chatter, silence); with words=true also word-level timings (seconds from take start).",
             properties: ["project": Self.projectProp, "take": Self.takeProp, "words": ["type": "boolean"]], required: ["take"]) { [unowned self] a in
            let t = try take(a)
            let folder = URL(fileURLWithPath: t.folder)
            guard var tr = try? Transcript.load(folder) else {
                throw SnatchError.notFound("no transcript yet (pipeline: \(t.pipeline ?? "not started"))")
            }
            if (a["words"] as? Bool) != true { tr.words = [] }
            struct Out: Encodable { var transcript: Transcript; var title: String?; var segments: TakeSegments? }
            let md = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
            return Out(transcript: tr, title: md.flatMap(SummaryText.title), segments: TakeSegments.load(folder))
        },

        Tool(name: "segment_take",
             description: "Re-detects a take's segments (good attempts, earlier attempts/flubs, chatter, no dialogue) from its existing transcript, with the title provider from Settings (or a word-timing heuristic when none is available). Segments are navigation only: files are never cut.",
             properties: ["project": Self.projectProp, "take": Self.takeProp,
                          "provider": ["type": "string", "enum": Providers.summary.map(\.id)]],
             required: ["take"], cancellable: true) { [unowned self] a in
            try await controller.pipeline.segment(try take(a), model: a["provider"] as? String)
        },

        Tool(name: "search_transcripts", description: "Full-text search over what was said in every take: takes containing all the words; \"exact phrase\" and prefix* work, punctuation is fine.",
             properties: ["query": ["type": "string"], "project": ["type": "string", "description": "Limit to one project."],
                          "raw": ["type": "boolean", "description": "Treat query as SQLite FTS5 syntax (OR, NOT, NEAR). Default false."]],
             required: ["query"]) { [unowned self] a in
            let pid = try (a["project"] as? String).map { try project(["project": $0]).id }
            return try library.search(a["query"] as? String ?? "", project: pid, raw: a["raw"] as? Bool == true)
        },

        Tool(name: "get_preview_frame",
             description: "A JPEG of what a source sees right now, to check framing: an output name (\"SCREEN 2\"), \"screen\"/\"camera\" for the first of each, or a device name. Works while recording.",
             properties: ["source": ["type": "string"], "max_side": ["type": "integer", "description": "Longest side in pixels (default 1280; 64 to 8192)."]],
             required: ["source"]) { [unowned self] a in
            let side = try Arg.int(a["max_side"], "max_side", 1...Int(Int32.max)) ?? 1280
            return MCPImage(data: try await controller.previewFrame(a["source"] as? String ?? "screen", maxSide: min(max(side, 64), 8192)))
        },

        Tool(name: "recover_takes", description: "Finishes takes interrupted by a crash or power loss (runs automatically at startup). Returns the takes that were recovered; one that could not be finished stays interrupted, with the reason in its problems (get_take), and is retried next time.",
             properties: [:]) { [unowned self] _ in await controller.recoverAll() },
    ] }
}
