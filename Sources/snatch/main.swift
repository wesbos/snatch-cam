import AVFoundation
import CoreGraphics
import Foundation
import SnatchCore

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
snatch — multi-source recorder

  snatch sources [--json]                      list displays, cameras, mics
  snatch permissions [--request]

  snatch project new NAME [--folder PATH]      create and switch to a project
  snatch project list | use NAME | show        NAME can be a unique prefix
  snatch project open PATH                     add back a project folder that is already on disk (reads its project.json)
  snatch scene [show] [--json]                 the current project's sources and settings
  snatch scene set [SOURCE/ENCODING OPTIONS]   change them (devices are remembered by fingerprint)

  snatch record [--seconds N] [--project NAME] [OPTIONS] [--status-json] [--json] [--no-post]
             record a take in the current project (OPTIONS override the scene for this take only)
             then transcribes and summarises it (skip with --no-post). Stops on Ctrl-C, SIGTERM or SIGHUP.
             --json prints the report, --status-json one health object a second; with either, stdout is
             JSON only and everything else goes to stderr.
  snatch record --out DIR [--seconds N] [OPTIONS] [--status-json] [--json] [--force]
             ad-hoc take into DIR, no project. Refuses a DIR that already holds a take (--force replaces it).

  snatch takes [--project NAME] [--json]
  snatch take show N | rate N good|bad|clear [--note TEXT] | trash N [--yes]
  snatch rescan [--project NAME]               rebuild the index from take.json files
  snatch recover [DIR] [--force]               finish interrupted takes (all projects, or under DIR)
                                              (--force: even a take that looks like it is still being recorded)
  snatch transcribe N|--missing|--all [--provider ID]
                                              (re)run transcript + summary: take N, takes without a transcript,
                                              or every take in the project
  snatch segments N [--redo] [--provider ID]   attempts, flubs and chatter found in take N (re-detect with --redo)
  snatch import [--matched | NAME…] [--all]    camera cards (Insta360…): list clips (the newest 12, or --all), copy
                                              the ones that match takes, or named clips (the card is only read)
  snatch preview screen|camera|NAME [--out F]  JPEG of what a source sees now (default: preview-HHMMSS.jpg)
  snatch search QUERY [--project NAME] [--raw] search what was said across takes: all the words, "exact phrase", prefix*
                                              (--raw: SQLite FTS5 syntax, e.g. intro OR outro)
  snatch config                                show providers, keys and models
  snatch config key PROVIDER --stdin | --clear store an API key in the Keychain: typed at a prompt, or piped in (xai, openai, groq, deepgram,
                                              assemblyai, elevenlabs, google, anthropic, custom)
  snatch config transcription PROVIDER|auto    which service transcribes takes (auto: first with a key, else apple)
  snatch config summary PROVIDER|auto          which service writes summaries
  snatch config model PROVIDER MODEL|default [--summary]   override a provider's model
  snatch config language CODE|auto|default     language spoken in takes (auto: the provider detects it; default: this Mac's)
  snatch config custom-url URL|none            base URL of an OpenAI-compatible server (…/v1)
  snatch mcp [--standalone]                    MCP server on stdio (for Claude Code and other agents). Relays to the
                                              app when it is running; --standalone always runs its own recorder.

  snatch selftest-drift [--clicks] [--ppm N] [--no-dropout] [--jitter-ms MS]
                                               dev: run the resampler against a simulated drifting device
  snatch tap-probe                             dev: count system-audio callbacks per 250 ms
  snatch monitor-test                          dev: monitor the scene, then record a 5 s take reusing the captures

  Snatch Cam.app --open takes|permissions|settings    dev: open that window at launch
  Snatch Cam.app --permissions                        dev: open the Permissions sheet

EXIT STATUS
  0 done · 1 failed · 3 done, with something to report (a take saved with problems, part of a batch failed)

SOURCE/ENCODING OPTIONS
  --display NAME|none  --camera NAME|none  --mic NAME|none  --system | --no-system
      (NAME can be a comma-separated list to record several: --display "RD280U,RD320UA")
  --audio-in "VIDEO=AUDIO,AUDIO"            audio embedded in a movie, e.g. --audio-in "SCREEN=MIC"
                                            (repeatable; "SCREEN=" for a silent movie; default: all audio)
  --screen-fps 30  --screen-size WxH|native|auto  --screen-long-edge 2560  --screen-mbps 60  --screen-8bit|--screen-10bit
  --screen-codec hevc|h264|proresProxy|proresLT
  --camera-codec hevc|h264|proresProxy|proresLT  --camera-mbps 45
  --screen-name SCREEN  --camera-name "TALKING HEAD"  --mic-name MIC
"""

guard let command = args.first else { print(usage); exit(0) }
args.removeFirst()
if ["-h", "--help", "help"].contains(command) { print(usage); exit(0) }

func openLibrary() -> Library {
    do { return try Library() } catch { fail("library: \(error)") }
}

func projectArg(_ lib: Library) -> Project {
    if let q = option("--project") { return require(try? lib.findProject(q), "no project matches \"\(q)\"") }
    return require(try? lib.currentProject(), "no current project — run `snatch project new NAME`")
}

switch command {
case "sources":
    allow("sources", flags: ["--json"])
    let all = SourceCatalog.all()
    if flag("--json") { printJSON(all) } else {
        for kind in [SourceKind.display, .camera, .microphone, .systemAudio] {
            print("\(kind.rawValue)s:")
            for s in all where s.kind == kind { print("  \(s.name)  [\(s.id)]  \(s.detail)") }
        }
    }

case "permissions":
    func show(_ s: AVAuthorizationStatus) -> String {
        switch s { case .authorized: "granted"; case .denied: "DENIED"; case .restricted: "restricted"; case .notDetermined: "not asked yet"; @unknown default: "?" }
    }
    allow("permissions", flags: ["--request"])
    if flag("--request") {
        _ = await AVCaptureDevice.requestAccess(for: .video)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = CGRequestScreenCaptureAccess()
    }
    print("camera:         \(show(AVCaptureDevice.authorizationStatus(for: .video)))")
    print("microphone:     \(show(AVCaptureDevice.authorizationStatus(for: .audio)))")
    print("screen capture: \(CGPreflightScreenCaptureAccess() ? "granted" : "NOT granted")")
    print("system audio:   checked when recording starts (System Settings › Privacy › Screen & System Audio Recording)")
    if AVCaptureDevice.authorizationStatus(for: .video) != .authorized || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized
        || !CGPreflightScreenCaptureAccess() { exitStatus = 1 }

case "project":
    let sub = args.first ?? "show"
    if sub == "-h" || sub == "--help" { print(usage); exit(0) }
    guard ["new", "open", "list", "use", "show"].contains(sub) else { fail("unknown subcommand \"\(sub)\": snatch project new|open|list|use|show") }
    if !args.isEmpty { args.removeFirst() }
    let lib = openLibrary()
    allow("project \(sub)", options: sub == "new" ? ["--folder"] : sub == "show" ? ["--project"] : [], positionals: ["new", "open", "use"].contains(sub) ? 1 : 0)
    switch sub {
    case "new":
        let folder = option("--folder").map { URL(fileURLWithPath: $0) }
        guard let name = args.first else { fail("snatch project new NAME") }
        do {
            let p = try lib.createProject(name: name, folder: folder)
            print("✓ \(p.name)  →  \(p.folder)")
            print(describe(p.scene))
        } catch { fail("\(error)") }
    case "open":
        guard let path = args.first else { fail("snatch project open PATH") }
        do {
            let p = try lib.openProject(folder: URL(fileURLWithPath: path))
            print("✓ \(p.name)  →  \(p.folder)  (\((try? lib.takes(project: p.id).count) ?? 0) takes)")
        } catch { fail("\(error)") }
    case "list":
        let current = (try? lib.currentProject())?.id
        for p in (try? lib.projects()) ?? [] {
            let n = (try? lib.takes(project: p.id).count) ?? 0
            print("\(p.id == current ? "●" : " ") \(p.name)  (\(n) takes)  \(p.folder)")
        }
    case "use":
        guard let q = args.first, let p = try? lib.findProject(q) else { fail("no project matches \"\(args.first ?? "")\"") }
        attempt { try lib.setCurrent(p.id) }
        print("● \(p.name)")
    case "show":
        let p = projectArg(lib)
        print("● \(p.name)  \(p.folder)")
        print(describe(p.scene))
    default: fail("snatch project new|open|list|use|show")
    }

case "scene":
    let lib = openLibrary()
    // Only `show` and `set` are subcommands; anything else is an option (`snatch scene --json`) or a mistake.
    var sub = "show"
    if let first = args.first, !first.hasPrefix("-") {
        guard ["show", "set"].contains(first) else { fail("snatch scene [show|set], not \"\(first)\"") }
        sub = first; args.removeFirst()
    }
    allow("scene \(sub)", flags: ["--json"], options: ["--project"], scene: sub == "set")
    var p = projectArg(lib)
    if sub == "set" {
        guard applySceneOptions(&p.scene) else { fail("nothing to set; see `snatch` for options") }
        attempt { try lib.updateScene(p.scene, project: p.id) }
    }
    if flag("--json") { printJSON(p.scene) } else { print("● \(p.name)"); print(describe(p.scene)) }

case "record":
    allow("record", flags: ["--status-json", "--json", "--no-post", "--force"], options: ["--seconds", "--out", "--project"], scene: true)
    let seconds = secondsOption()
    let statusJSON = flag("--status-json")
    let json = flag("--json")
    machineOutput = json || statusJSON
    // Before any device opens: a Ctrl-C or kill during the start then stops the take instead of abandoning it.
    StopSignals.install()
    if let out = option("--out") {
        // Ad-hoc take: no project, sources from options only.
        if args.contains("--project") || args.contains("--no-post") { fail("--project and --no-post do not apply to `record --out` (it has no project and is never transcribed)") }
        let dir = URL(fileURLWithPath: out)
        // The writers replace files of the same name: never over an earlier take unless asked to.
        let replacing = holdsATake(dir)
        if let replacing, !flag("--force") { fail("\(out) already holds a take (\(replacing)); choose another folder, or pass --force to replace it") }
        _ = flag("--force")
        await PowerAssertion.wakeDisplays()
        var scene = Scene()
        applySceneOptions(&scene)
        guard !scene.isEmpty else { fail("choose at least one source") }
        let cfg: TakeConfig
        do { cfg = try scene.makeConfig(folder: dir, strict: true).0 } catch { fail("\(error)") }
        say(describe(scene))
        if replacing != nil {
            // Replaced means replaced: a SCREEN 2.mov the new scene doesn't write would otherwise sit beside the new
            // take as if it belonged to it. To the Trash, not deleted, in case --force was a mistake; and only now,
            // once the new take's sources are known to be valid.
            do { try trashTakeFiles(in: dir) } catch { fail("could not clear \(out) for --force: \(error)") }
        }
        let session = TakeSession(config: cfg)
        // A sleep mid-take is marked in it (the project path gets this from SnatchController).
        let sleepWatcher = SleepWatcher { session.noteSleep(waking: $0 == .didWake) }
        defer { withExtendedLifetime(sleepWatcher) {} }
        do { try await session.start() } catch { fail("\(error)") }
        say("● recording to \(cfg.folder.path)  (Ctrl-C to stop)")
        await waitWhileRecording(seconds: seconds, from: session.originWall, statusJSON: statusJSON) { session.health() }
        say("■ stopping…")
        do { printReport(try await session.stop(), json: json) } catch SnatchError.cancelled { say("cancelled before the take began; nothing was recorded"); exitStatus = 1 } catch { fail("\(error)") }
        StopSignals.restore()
    } else {
        if flag("--force") { fail("--force only applies to `record --out DIR`") }
        let post = !flag("--no-post")
        let lib = openLibrary()
        let current = (try? lib.currentProject())?.id
        let project = projectArg(lib)
        var scene = project.scene
        let overridden = applySceneOptions(&scene)
        let controller = SnatchController(library: lib)
        let started: SnatchController.Started
        do { started = try await controller.start(projectName: project.name, scene: overridden ? scene : nil) } catch { fail("\(error)") }
        say(describe(scene))
        for r in started.sources where r.tier != .exact || r.ambiguous {
            say("  ↳ \(r.role): stored \"\(r.stored)\" matched \"\(r.found ?? "?")\" by \(r.tier?.rawValue ?? "?")\(r.ambiguous ? " (AMBIGUOUS — more than one candidate)" : "")")
        }
        say(String(format: "● %@ take %03d  %@  (Ctrl-C to stop)", started.project, started.take, started.startTimecode ?? ""))
        await waitWhileRecording(seconds: seconds, from: started.startsAt, statusJSON: statusJSON) { controller.status().health }
        say("■ stopping…")
        do {
            let s = try await controller.stop()
            StopSignals.restore()
            // `--project X` records one take there; it does not change which project every later command uses.
            if let current, current != project.id { try? lib.setCurrent(current) }
            say(String(format: "take %03d  %.1f s  %@", s.take, s.durationSeconds ?? 0, s.folder))
            printReport(s.report, json: json)
            if post, let t = try lib.take(folder: s.folder) {
                say("… transcribing")
                do {
                    let o = try await controller.pipeline.process(t)
                    say("✓ transcript (\(o.provider), \(o.words) words)" + (o.summaryProvider.map { ", summary (\($0))" } ?? o.summaryError.map { ", summary failed: \($0)" } ?? ", no summarizer available"))
                } catch { say("✗ transcription: \(error)"); exitStatus = 3 }
            }
        } catch SnatchError.cancelled {
            if let current, current != project.id { try? lib.setCurrent(current) }
            say("cancelled before the take began; nothing was recorded"); exitStatus = 1
        } catch {
            if let current, current != project.id { try? lib.setCurrent(current) }
            fail("\(error)")
        }
    }

case "takes":
    allow("takes", flags: ["--json"], options: ["--project"])
    let lib = openLibrary()
    let p = projectArg(lib)
    let takes = (try? lib.takes(project: p.id)) ?? []
    if flag("--json") { printJSON(takes) } else {
        print("● \(p.name)  \(takes.count) takes  (\(takes.filter { $0.rating == .good }.count) good)")
        for t in takes { print("  " + formatTake(t)) }
    }

case "take":
    allow("take", flags: ["--yes"], options: ["--project", "--note"], positionals: 3)
    let lib = openLibrary()
    let p = projectArg(lib)
    // Options come out first, so what is left really is `SUB N [RATING]`.
    let note = option("--note")
    guard args.count >= 2, let n = Int(args[1]) else { fail("snatch take show|rate|trash N") }
    let sub = args[0]
    guard let t = try? lib.take(number: n, project: p.id) else { fail("no take \(n) in \(p.name)") }
    switch sub {
    case "show":
        print(formatTake(t)); print("  \(t.folder)")
        if let m = try? TakeManifest.load(URL(fileURLWithPath: t.folder)) {
            print("  timecode \(m.startTimecode)")
            for pr in m.report?.problems ?? [] { print("  ⚠ \(pr)") }
        }
        print("  post-take: \(t.pipeline ?? "not run")" + (t.titleError.map { " (title failed: \($0))" } ?? ""))
        if let s = try? String(contentsOf: URL(fileURLWithPath: t.folder).appendingPathComponent("summary.md"), encoding: .utf8) { print(s) }
    case "rate":
        guard args.count >= 3 else { fail("snatch take rate N good|bad|clear [--note TEXT]") }
        let rating: TakeRating? = args[2] == "clear" ? nil : require(TakeRating(rawValue: args[2]), "good, bad or clear")
        print(formatTake(attempt { try lib.rate(take: t, rating, note: note) }))
    case "trash":
        if !flag("--yes") {
            print("Move take \(n) (\(URL(fileURLWithPath: t.folder).lastPathComponent)) to the Trash? [y/N] ", terminator: "")
            guard readLine()?.lowercased().hasPrefix("y") == true else { print("not deleted"); exit(1) }
        }
        let where_ = attempt { try lib.trash(take: t) }
        print(where_.map { "moved take \(n) to the Trash: \($0.path)" } ?? "take \(n)'s folder was already gone; removed it from the list")
    default: fail("snatch take show|rate|trash N")
    }

case "transcribe":
    allow("transcribe", flags: ["--all", "--missing"], options: ["--project", "--provider"], positionals: 1)
    let lib = openLibrary()
    let p = projectArg(lib)
    let provider = option("--provider")
    var batch: [TakeRecord]?
    if flag("--all") { batch = attempt { try lib.takes(project: p.id) } }
    if flag("--missing") {
        let done = attempt { try lib.transcriptProviders(project: p.id) }
        batch = attempt { try lib.takes(project: p.id) }.filter { done[$0.id] == nil && $0.pipeline != PipelineStatus.noSpeech }
    }
    if let batch {
        if batch.isEmpty { print("nothing to transcribe") }
        for t in batch {
            do {
                let o = try await PostTakePipeline(library: lib).process(t, provider: provider)
                print("✓ take \(t.number): \(o.words) words (\(o.provider))")
            } catch { print("✗ take \(t.number): \(error)"); exitStatus = 3 }
        }
        exit(exitStatus)
    }
    guard let n = args.first.flatMap(Int.init), let t = attempt({ try lib.take(number: n, project: p.id) }) else { fail("snatch transcribe N|--missing|--all") }
    do {
        let o = try await PostTakePipeline(library: lib).process(t, provider: provider)
        print("✓ take \(n): \(o.words) words (\(o.provider))" + (o.summaryProvider.map { ", summary (\($0))" } ?? o.summaryError.map { ", summary failed: \($0)" } ?? ""))
        let folder = URL(fileURLWithPath: t.folder)
        if let s = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8) { print(s) }
    } catch { fail("\(error)") }

case "segments":
    // snatch segments N [--redo] [--provider ID]
    allow("segments", flags: ["--redo"], options: ["--project", "--provider"], positionals: 1)
    let lib = openLibrary()
    let p = projectArg(lib)
    let redo = flag("--redo"), provider = option("--provider")
    guard let n = args.first.flatMap(Int.init), let t = attempt({ try lib.take(number: n, project: p.id) }) else { fail("snatch segments N [--redo]") }
    let folder = URL(fileURLWithPath: t.folder)
    var segs = TakeSegments.load(folder)
    if segs == nil || redo {
        do { segs = try await PostTakePipeline(library: lib).segment(t, model: provider) } catch { fail("\(error)") }
    }
    guard let segs else { fail("no segments") }
    let mark: [TakeSegments.Segment.Kind: String] = [.good: "✓", .alt: "↺", .chatter: "…", .silence: " "]
    print("take \(n) · \(segs.method)")
    for s in segs.segments {
        print(String(format: "  %@ %3d:%05.2f–%3d:%05.2f  %-7@ %@", mark[s.kind]!, Int(s.start) / 60, s.start.truncatingRemainder(dividingBy: 60),
                     Int(s.end) / 60, s.end.truncatingRemainder(dividingBy: 60), s.kind.rawValue, s.label))
    }

case "import":
    // snatch import                 list clips on mounted camera cards for the current project
    // snatch import --matched       copy every clip that overlaps a take
    // snatch import NAME…           copy these clips (file names on the card)
    allow("import", flags: ["--matched", "--all"], options: ["--project"], positionals: .max)
    let lib = openLibrary()
    let p = projectArg(lib)
    let matchedOnly = flag("--matched"), listAll = flag("--all")
    let vols = ExternalMedia.cards()
    if vols.isEmpty { print("no camera cards mounted"); exit(0) }
    let takes = attempt { try lib.takes(project: p.id) }
    var found = Set<String>()
    for v in vols {
        let card = await ExternalMedia.scan(v)
        let sugg = ExternalMedia.suggest(card, takes: takes, library: lib)
        let pick = matchedOnly ? sugg.filter { $0.take != nil && !$0.imported } : sugg.filter { args.contains($0.clip.name) }
        found.formUnion(pick.map(\.clip.name))
        // Names were given but none is on this card: say nothing here; the names never found are reported below.
        if pick.isEmpty, !args.isEmpty, !matchedOnly { continue }
        if pick.isEmpty {
            print("\(card.camera) on \(card.volumeName): \(card.clips.count) clips, \(sugg.filter(\.imported).count) imported")
            if !listAll, sugg.count > 12 { print("  (the newest 12 of \(sugg.count); --all lists every clip)") }
            for s in listAll ? sugg[...] : sugg.suffix(12) {
                let when = s.clip.start?.formatted(date: .abbreviated, time: .shortened) ?? "?"
                let take = (s.take.map { String(format: "→ take %03d (%+.0f s)", $0.number, s.offset ?? 0) } ?? "")
                    + (s.alsoIn.isEmpty ? "" : "  also during take \(s.alsoIn.map { String($0.number) }.joined(separator: ", "))")
                print("  \(s.imported ? "✓" : " ") \(s.clip.name)  \(when)  \(Int(s.clip.duration ?? 0))s  \(take)")
            }
            continue
        }
        for s in pick {
            do {
                let dest = try await ExternalMedia.importClip(s, card: card, project: p, library: lib)
                print("✓ \(s.clip.name) → \(dest.path)")
                if s.take == nil {
                    if let t = try? await PostTakePipeline(library: lib).transcribeClip(dest) { print("  transcript (\(t.provider)): \(t.text.prefix(100))") }
                }
            } catch { print("✗ \(s.clip.name): \(error)"); exitStatus = 3 }
        }
    }
    if !matchedOnly {
        for name in args where !found.contains(name) { print("✗ \(name): no clip of that name on a mounted card"); exitStatus = 3 }
    }

case "search":
    allow("search", flags: ["--raw"], options: ["--project"], positionals: .max)
    let lib = openLibrary()
    let pid = option("--project").map { require(try? lib.findProject($0), "no project matches \"\($0)\"").id }
    let raw = flag("--raw")
    guard !args.isEmpty else { fail("snatch search QUERY") }
    let hits: [Library.SearchHit]
    do { hits = try lib.search(args.joined(separator: " "), project: pid, raw: raw) } catch { fail("\(error)") }
    if hits.isEmpty { print("no matches") }
    for h in hits { print(String(format: "%@ %@ take %03d  %@", h.rating == .good ? "✓" : h.rating == .bad ? "✗" : "·", h.project, h.take, h.snippet)) }

case "config":
    allow("config", flags: ["--clear", "--summary", "--stdin"], positionals: 3)
    let lib = openLibrary()
    var settings = lib.transcriptionSettings
    func known(_ id: String) -> String {
        guard Providers.info(id) != nil else { fail("unknown provider \(id) (\(Providers.all.map(\.id).joined(separator: ", ")))") }
        return id
    }
    let clear = flag("--clear"), summaryModel = flag("--summary")
    switch args.first {
    case nil:
        print("transcription: \(settings.transcription ?? "auto") → \(settings.effectiveTranscription)")
        print("summary:       \(settings.summary ?? "auto") → \(settings.effectiveSummary)")
        print("language:      \(settings.language ?? "default") → \(settings.languageCode ?? "detected by the provider")")
        if let u = settings.customBaseURL { print("custom URL:    \(u)") }
        for p in Providers.all {
            let key = !p.needsKey ? "no key needed" : Credentials.keyFromEnvironment(p.id) ? "key from \(p.envKey!)" : Credentials.hasKey(p.id) ? "key saved" : "no key"
            let models = [settings.transcriptionModel(p.id).map { "stt \($0)" }, settings.summaryModel(p.id).map { "summary \($0)" }].compactMap { $0 }
            print(String(format: "  %-11@ %-16@ %@", p.id, key, models.joined(separator: ", ")))
        }
    case "xai-key"?, "key"?:   // "xai-key": older spelling of "key xai"
        let stdin = flag("--stdin")
        let rest = args[0] == "xai-key" ? ["xai"] + args.dropFirst() : Array(args.dropFirst())
        guard let first = rest.first else { fail("snatch config key PROVIDER [--stdin | --clear]") }
        let id = known(first)
        if Providers.info(id)?.needsKey == false { fail("\(id) needs no key") }
        do {
            if clear { try Credentials.setKey(nil, for: id); print("\(id) key removed") }
            else if stdin || rest.count >= 2 {
                // An argument is in the shell history and in `ps` for as long as this runs: prefer --stdin.
                if !stdin { FileHandle.standardError.write(Data("warning: a key given as an argument stays in your shell history; use `snatch config key \(id) --stdin`\n".utf8)) }
                let key = (stdin ? readSecret(prompt: "\(Providers.info(id)?.name ?? id) API key (not shown): ") : rest[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { fail("no key given") }
                try Credentials.setKey(key, for: id)
                print("\(id) key saved to the Keychain")
            }
            else { print(Credentials.hasKey(id) ? "\(id) key is set" : "no \(id) key set") }
        } catch { fail("\(error)") }
    case "transcription"?, "summary"?:
        guard args.count >= 2 else { fail("snatch config \(args[0]) PROVIDER|auto") }
        let v = args[1] == "auto" ? nil : known(args[1])
        let cap: ProviderInfo.Capability = args[0] == "summary" ? .summary : .transcription
        if let v, !Providers.info(v)!.capabilities.contains(cap) { fail("\(v) doesn't do \(cap.rawValue)") }
        if args[0] == "summary" { settings.summary = v } else { settings.transcription = v }
        attempt { try lib.saveTranscriptionSettings(settings) }
        print("\(args[0]): \(v ?? "auto")")
    case "model"?:
        guard args.count >= 3 else { fail("snatch config model PROVIDER MODEL|default [--summary]") }
        let id = known(args[1]), m = args[2] == "default" ? nil : args[2]
        let cap: ProviderInfo.Capability = summaryModel ? .summary : .transcription
        guard Providers.info(id)!.capabilities.contains(cap) else { fail("\(id) doesn't do \(cap.rawValue), so it has no \(cap.rawValue) model") }
        if summaryModel { settings.summaryModels[id] = m } else { settings.models[id] = m }
        attempt { try lib.saveTranscriptionSettings(settings) }
        print("\(id) \(summaryModel ? "summary" : "transcription") model: \(m ?? "default")")
    case "language"?:
        guard args.count >= 2 else { fail("snatch config language CODE|auto|default") }
        settings.language = args[1] == "default" ? nil : args[1].lowercased()
        attempt { try lib.saveTranscriptionSettings(settings) }
        print("language: \(settings.language ?? "default") → \(settings.languageCode ?? "detected by the provider")")
    case "custom-url"?:
        guard args.count >= 2 else { fail("snatch config custom-url URL") }
        do { settings.customBaseURL = args[1] == "none" ? nil : try TranscriptionSettings.validBaseURL(args[1]) } catch { fail("\(error)") }
        attempt { try lib.saveTranscriptionSettings(settings) }
        print("custom URL: \(settings.customBaseURL ?? "none")")
    default: fail("snatch config [key|transcription|summary|model|language|custom-url] …")
    }

case "preview":
    // snatch preview screen|camera|NAME [--out FILE.jpg]
    allow("preview", options: ["--out"], positionals: 1)
    // An explicit --out is replaced, as asked. The default name is new each time, so nothing is overwritten.
    let stamp = DateFormatter(); stamp.dateFormat = "HHmmss"
    let out = option("--out") ?? "preview-\(stamp.string(from: Date())).jpg"
    let lib = openLibrary()
    do {
        let jpg = try await SnatchController(library: lib).previewFrame(args.first ?? "screen")
        try jpg.write(to: URL(fileURLWithPath: out))
        print("✓ \(out)  (\(jpg.count / 1024) KB)")
    } catch { fail("\(error)") }

case "rescan":
    allow("rescan", options: ["--project"])
    let lib = openLibrary()
    let p = projectArg(lib)
    let r: Library.RescanResult
    do { r = try lib.rescan(project: p) } catch { fail("\(error)") }
    print("● \(p.name): \(r.indexed) takes indexed, \(r.removed) missing removed")
    for s in r.skipped { print("  ! skipped \(s)") }

case "recover":
    allow("recover", flags: ["--force"], positionals: 1)
    var takes: [URL] = []
    let force = flag("--force")
    let lib = args.first == nil ? openLibrary() : nil
    if let dir = args.first {
        takes = Recovery.findInterrupted(under: URL(fileURLWithPath: dir), includingLive: force)
    } else {
        for p in (try? lib!.projects()) ?? [] { takes += Recovery.findInterrupted(under: p.takesFolder, depth: 1, includingLive: force) }
    }
    if takes.isEmpty { print("no interrupted takes") }
    for t in takes {
        do {
            let r = try await Recovery.recover(t, force: force)
            print(String(format: "✓ %@  %.1f s", t.lastPathComponent, r.durationSeconds))
            for (f, d) in r.files.sorted(by: { $0.key < $1.key }) { print(String(format: "    %@  %.3f s", f, d)) }
            for n in r.notes { print("    ! \(n)") }
        } catch { print("✗ \(t.lastPathComponent): \(error)"); exitStatus = 3 }
        if let lib, let p = try? lib.projects().first(where: { t.path.hasPrefix($0.takesFolder.path) }) { _ = try? lib.indexTake(folder: t, project: p) }
    }

case "mcp":
    // If the app is running, relay to it (one engine, and the window shows what the agent does).
    // The endpoint must answer: a file left by a crashed app would send every request nowhere.
    allow("mcp", flags: ["--standalone"])
    if !flag("--standalone"), let e = await MCPEndpoint.reachable() {
        await MCPRelay.run(to: e)
    } else {
        let controller = SnatchController(library: openLibrary())
        // An agent host ends its servers with SIGTERM, not by closing stdin: finish a running take before going.
        var sources: [DispatchSourceSignal] = []
        for s in [SIGTERM, SIGHUP, SIGINT] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            src.setEventHandler { Task { if controller.isRecording { _ = try? await controller.stop() }; exit(0) } }
            src.resume()
            sources.append(src)
        }
        await MCPServer(controller: controller).run()
        withExtendedLifetime(sources) {}
    }

case "monitor-test":
    // Dev: monitor the current scene, then record reusing the open captures.
    allow("monitor-test")
    let c = SnatchController(library: openLibrary())
    var t = Date()
    do { try await c.startMonitoring() } catch { fail("\(error)") }
    let names = ((try? c.library.currentProject())?.scene.videos ?? []).map(\.name)
    print(String(format: "monitoring after %.2f s; frames: %@", Date().timeIntervalSince(t),
                 names.map { "\($0) \(c.liveSession?.latestFrame($0) != nil ? "yes" : "no")" }.joined(separator: ", ")))
    try? await Task.sleep(for: .seconds(3))
    if let h = c.liveSession?.health() { print("levels:", h.audio.map { "\($0.name) \(Int($0.peakDBFS.max() ?? -120)) dB" }) }
    t = Date()
    let started = await attemptAsync { try await c.start() }
    print(String(format: "recording take %d after %.2f s (reused captures)", started.take, Date().timeIntervalSince(t)))
    try? await Task.sleep(for: .seconds(5))
    let stopped = await attemptAsync { try await c.stop() }
    print(String(format: "stopped: %.2f s, problems %@", stopped.durationSeconds ?? 0, stopped.problems.description))
    print(stopped.folder)

case "tap-probe":
    allow("tap-probe")
    await attemptAsync { try await tapProbe() }

case "selftest-drift":
    attempt { try selftestDrift() }

default:
    FileHandle.standardError.write(Data("unknown command \"\(command)\"\n\n\(usage)\n".utf8)); exit(1)
}
exit(exitStatus)
