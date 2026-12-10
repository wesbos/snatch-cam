import AVFoundation
import Foundation

/// Values of TakeRecord.pipeline. Anything starting with "failed: " carries the error.
public enum PipelineStatus {
    public static let queued = "queued"
    public static let transcribing = "transcribing"
    public static let summarizing = "summarizing"
    public static let segmenting = "segmenting"
    public static let done = "done"
    public static let noSpeech = "no speech"
    /// Was running when the app or process quit.
    public static let interrupted = "interrupted"
    public static let failedPrefix = "failed: "
    public static let running: Set<String> = [queued, transcribing, summarizing, segmenting]
}

/// After a take: transcribe the mic (word level), write transcript.json/.srt/.txt, write a short title to summary.md, index for search.
/// The provider is the one chosen in Settings, or the first with a key; otherwise Apple's on-device models, so it always works offline.
public final class PostTakePipeline: @unchecked Sendable {
    let library: Library
    /// Overrides Settings › Transcription › Language for this pipeline: a language code, or "auto" to detect.
    public var language: String?

    /// What the provider is given: a code, or nil to detect the language.
    var languageCode: String? {
        var s = library.transcriptionSettings
        if let language { s.language = language }
        return s.languageCode
    }

    /// Stand-ins for the configured providers (tests: no Keychain, no network).
    var providers: (transcriber: any TranscriptionProvider, summarizer: (any Summarizer)?)?
    /// Seconds a take may spend in the pipeline before it is stopped and marked failed, so one stuck job (a provider
    /// that never answers, a model download that never ends) cannot hold every later take. Default: 15 minutes plus
    /// four times the take's length.
    public var deadline: @Sendable (TakeRecord) -> Double = { 900 + 4 * ($0.durationSeconds ?? 3600) }

    /// Take folders queued or running anywhere in this process: a take is never processed twice at once.
    private static let busy = Locked<Set<String>>([])
    // The background queue: one take at a time, in order.
    private let lock = NSLock()
    private var pending: [(take: TakeRecord, provider: String?)] = []
    private var current: (folder: String, task: Task<Void, Never>)?
    private var runner: Task<Void, Never>?

    public init(library: Library) {
        self.library = library
        library.scrubStoredFailures()
        library.markAbandonedPipelines()
    }

    /// The provider for a take: `preference` (an id) or the configured one from Settings.
    public static func transcriber(_ preference: String? = nil, library: Library? = nil) throws -> any TranscriptionProvider {
        let settings = library?.transcriptionSettings ?? TranscriptionSettings()
        return try ProviderFactory.transcriber(preference ?? settings.effectiveTranscription, settings: settings)
    }

    public static func summarizer(_ preference: String? = nil, library: Library? = nil) -> (any Summarizer)? {
        let settings = library?.transcriptionSettings ?? TranscriptionSettings()
        return ProviderFactory.summarizer(preference ?? settings.effectiveSummary, settings: settings)
    }

    /// The audio to transcribe: the mic WAV, else any WAV in the take.
    static func speechAudio(in folder: URL) throws -> URL {
        let m = try TakeManifest.load(folder)
        let audio = m.files.filter { $0.kind == "audio" }
        guard let f = audio.first(where: { $0.source?.kind == .microphone }) ?? audio.first else {
            throw SnatchError.notFound("no audio file in this take to transcribe")
        }
        return folder.appendingPathComponent(f.name)
    }

    static func isBusyAnywhere(_ folder: String) -> Bool { busy.value.contains(folder) }

    public struct Output: Codable, Sendable {
        public var take: Int
        public var provider: String
        public var words: Int
        public var summaryProvider: String?
        public var summaryError: String?
        public var segments: Int?
    }

    /// Claims a take for this process, or says why not: already queued or running here, or running in another live
    /// process (the app and a `snatch` CLI share the library). Never touches the take's status.
    private func claim(_ take: TakeRecord) throws {
        let label = String(format: "take %03d", take.number)
        // Its files are still open and growing (this app, or `snatch record` in a terminal): there is no audio to send yet.
        if library.isBeingRecorded(URL(fileURLWithPath: take.folder)) {
            throw SnatchError.capture("\(label) is still being recorded; transcribe it once it has stopped")
        }
        if let pid = library.pipelineOwner(take: take.id), pid != getpid(), Library.isAlive(pid),
           PipelineStatus.running.contains((try? library.take(id: take.id))?.pipeline ?? "") {
            throw SnatchError.capture("\(label) is being transcribed by another Snatch Cam process (pid \(pid))")
        }
        guard Self.busy.mutate({ $0.insert(take.folder).inserted }) else {
            throw SnatchError.capture("\(label) is already queued or being transcribed")
        }
        library.setPipelineOwner(getpid(), take: take.id)
    }

    private func release(_ take: TakeRecord) {
        library.setPipelineOwner(nil, take: take.id)
        Self.busy.mutate { _ = $0.remove(take.folder) }
    }

    /// Transcribes, titles and segments a take now, waiting until done. Throws without touching the take when it
    /// is already queued or running (two pipelines would write the same files and pay for two uploads).
    @discardableResult
    public func process(_ take: TakeRecord, provider: String? = nil, summary summaryPref: String? = nil) async throws -> Output {
        try claim(take)
        defer { release(take) }
        return try await processClaimed(take, provider: provider, summary: summaryPref)
    }

    private func processClaimed(_ take: TakeRecord, provider: String?, summary summaryPref: String? = nil) async throws -> Output {
        do {
            try Task.checkCancellation()
            let label = String(format: "take %03d", take.number)
            return try await Deadline.run(seconds: deadline(take), "transcribing \(label)") { [self] in
                try await run(take, provider: provider, summary: summaryPref)
            }
        } catch is CancellationError {
            // Cancelled (`cancel(folder:)`, or the caller's task): not a failure, and it can be run again.
            try? library.setPipeline(PipelineStatus.interrupted, take: take.id)
            throw CancellationError()
        } catch {
            // The status is shown in the app and returned by MCP's list_takes, and callers print what is thrown:
            // neither may carry a key or a request URL.
            try? library.setPipeline(PipelineStatus.failedPrefix + Redact.describe(error), take: take.id)
            throw Redact.sanitized(error)
        }
    }

    private func run(_ take: TakeRecord, provider: String?, summary summaryPref: String?) async throws -> Output {
        let folder = URL(fileURLWithPath: take.folder)
        // After the deadline this work is abandoned, not awaited: once cancelled it must not write a status again.
        func status(_ s: String) throws { try Task.checkCancellation(); try library.setPipeline(s, take: take.id) }
        do {
            try status(PipelineStatus.transcribing)
            try? library.setTitleError(nil, take: take.id)
            let audio = try Self.speechAudio(in: folder)
            let transcriber = try providers?.transcriber ?? Self.transcriber(provider, library: library)
            let summarizer = { [self] in providers.map(\.summarizer) ?? Self.summarizer(summaryPref, library: library) }
            let transcript = try await transcriber.transcribe(audio, language: languageCode).withCoarseWords(duration: take.durationSeconds)
            try Task.checkCancellation()
            try transcript.write(to: folder)
            var out = Output(take: take.number, provider: transcript.provider, words: transcript.words.count)

            var summary: String?
            // A near-silent take (room tone, a stray "you") has nothing to summarise.
            if transcript.words.count >= 5 || (transcript.words.isEmpty && transcript.text.split(separator: " ").count >= 5),
               let s = summarizer() {
                try status(PipelineStatus.summarizing)
                let project = (try? library.project(id: take.projectID))?.name ?? ""
                let context = String(format: "Project: %@. Take %03d, %.0f seconds.", project, take.number, take.durationSeconds ?? 0)
                do {
                    summary = SummaryPrompt.markdown(fromReply: try await s.summarize(transcript, context: context))
                    try Task.checkCancellation()
                    try summary!.write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
                    out.summaryProvider = s.name
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    out.summaryError = Redact.describe(error)
                    // The background path drops `Output`: without this the take ends "done", untitled, with no reason.
                    try? library.setTitleError("\(s.name): \(Redact.describe(error))", take: take.id)
                }
            }
            // A summary left from an earlier run describes the old transcript.
            try Task.checkCancellation()
            if summary == nil { try? FileManager.default.removeItem(at: folder.appendingPathComponent("summary.md")) }
            try library.saveTranscript(transcript, summary: summary, take: take.id)

            // Attempts, flubs and chatter for the scrub bar (never fatal: a take without segments is still fine).
            try status(PipelineStatus.segmenting)
            let segs = await Segmenter.segment(transcript, duration: take.durationSeconds, model: summarizer())
            // A job stopped by its deadline or by Cancel is abandoned, not awaited: it must not write into a take
            // that may already be queued again.
            try Task.checkCancellation()
            try? segs.write(to: folder)
            out.segments = segs.segments.count
            let silent = transcript.words.isEmpty && transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            try status(silent ? PipelineStatus.noSpeech : PipelineStatus.done)
            return out
        }
    }
}

// MARK: - Background queue

extension PostTakePipeline {
    /// Queues a take (by folder) for `process`, one at a time and in order: a batch re-transcription doesn't upload
    /// ten files at once. Returns false, and queues nothing, when the take is already queued or running.
    @discardableResult
    public func enqueue(folder: String, provider: String? = nil) -> Bool {
        guard let t = try? library.take(folder: folder), (try? claim(t)) != nil else { return false }
        try? library.setPipeline(PipelineStatus.queued, take: t.id)
        lock.withLock {
            pending.append((t, provider))
            if runner == nil { runner = Task.detached { [self] in await drain() } }
        }
        return true
    }

    private func drain() async {
        while true {
            let job: Task<Void, Never>? = lock.withLock {
                guard !pending.isEmpty else { runner = nil; return nil }
                let next = pending.removeFirst()
                let task = Task.detached { [self] in
                    _ = try? await processClaimed(next.take, provider: next.provider)
                    lock.withLock { current = nil }
                    release(next.take)
                }
                current = (next.take.folder, task)
                return task
            }
            guard let job else { return }
            await job.value
        }
    }

    /// Takes a take out of the queue, or stops it if it is running. Either way its status becomes "interrupted"
    /// and it can be queued again. Returns false when the take is not queued or running here.
    @discardableResult
    public func cancel(folder: String) -> Bool {
        let (waiting, running) = lock.withLock { () -> (TakeRecord?, Task<Void, Never>?) in
            if let i = pending.firstIndex(where: { $0.take.folder == folder }) { return (pending.remove(at: i).take, nil) }
            return (nil, current?.folder == folder ? current?.task : nil)
        }
        if let waiting {
            try? library.setPipeline(PipelineStatus.interrupted, take: waiting.id)
            release(waiting)
        }
        running?.cancel()
        return waiting != nil || running != nil
    }

    /// Empties the queue and stops the running take.
    public func cancelAll() {
        let folders = lock.withLock { pending.map(\.take.folder) + [current?.folder].compactMap { $0 } }
        for f in folders { cancel(folder: f) }
    }

    /// Whether a take is queued or running in this process.
    public func isBusy(folder: String) -> Bool { Self.busy.value.contains(folder) }

    /// Waits until the queue is empty (e.g. before the process exits).
    public func waitForQueue() async {
        while let r = lock.withLock({ runner }) { await r.value }
    }
}

/// Runs work against a clock.
enum Deadline {
    /// Runs `work`; after `seconds` cancels it and throws. Returns as soon as either happens: work that ignores
    /// cancellation is left behind rather than awaited, so it cannot hold the caller (or the queue behind it).
    static func run<T: Sendable>(seconds: Double, _ what: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        typealias State = (continuation: CheckedContinuation<T, Error>?, worker: Task<Void, Never>?, timer: Task<Void, Never>?, cancelled: Bool)
        let state = Locked<State>((nil, nil, nil, false))
        let finish: @Sendable (Result<T, Error>) -> Void = { r in
            let (c, timer) = state.mutate { s -> (CheckedContinuation<T, Error>?, Task<Void, Never>?) in defer { s.continuation = nil }; return (s.continuation, s.timer) }
            timer?.cancel()
            c?.resume(with: r)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                state.mutate { $0.continuation = c }
                let worker = Task {
                    do { finish(.success(try await work())) } catch { finish(.failure(error)) }
                }
                let timer = Task {
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled else { return }
                    let limit = seconds >= 120 ? "\(Int(seconds / 60)) min" : "\(Int(seconds)) s"
                    finish(.failure(SnatchError.writer("\(what) took longer than \(limit) and was stopped")))
                    worker.cancel()
                }
                if state.mutate({ s in s.worker = worker; s.timer = timer; return s.cancelled }) { worker.cancel(); finish(.failure(CancellationError())) }
            }
        } onCancel: {
            state.mutate { s in s.cancelled = true; return s.worker }?.cancel()
            finish(.failure(CancellationError()))
        }
    }
}

extension PostTakePipeline {
    /// Transcribes an imported clip on its own (b-roll, clips outside a take): `<clip>.transcript.json` / `.txt`
    /// next to it, with the provider chosen in Settings.
    @discardableResult
    public func transcribeClip(_ clip: URL) async throws -> Transcript {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("snatch-clip-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        // Streamed to the WAV a buffer at a time: an hour-long clip is 230 MB of floats, which never needs to be in memory.
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        var frames = 0
        do {
            let f = try AVAudioFile(forWriting: wav, settings: fmt.settings)
            var b: AVAudioPCMBuffer?
            try await ExternalSync.readMono(clip, rate: 16_000) { chunk in
                guard let base = chunk.baseAddress, !chunk.isEmpty else { return }
                if b == nil || b!.frameCapacity < chunk.count { b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(chunk.count)) }
                guard let b else { throw SnatchError.writer("out of memory converting \(clip.lastPathComponent)") }
                b.frameLength = AVAudioFrameCount(chunk.count)
                b.floatChannelData![0].update(from: base, count: chunk.count)
                try f.write(from: b)
                frames += chunk.count
            }
        }
        var t = try await Self.transcriber(nil, library: library).transcribe(wav, language: languageCode)
        t = t.withCoarseWords(duration: Double(frames) / 16_000)
        t.source = clip.lastPathComponent
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        let base = clip.deletingPathExtension()
        try enc.encode(t).write(to: base.appendingPathExtension("transcript.json"), options: .atomic)
        try (t.text + "\n").write(to: base.appendingPathExtension("transcript.txt"), atomically: true, encoding: .utf8)
        return t
    }

    /// Re-detects segments from the existing transcript (no new transcription).
    @discardableResult
    public func segment(_ take: TakeRecord, model preference: String? = nil) async throws -> TakeSegments {
        let folder = URL(fileURLWithPath: take.folder)
        let transcript = try Transcript.load(folder)
        let segs = await Segmenter.segment(transcript, duration: take.durationSeconds, model: Self.summarizer(preference, library: library))
        try segs.write(to: folder)
        return segs
    }
}

extension Transcript {
    public static func load(_ folder: URL) throws -> Transcript {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try dec.decode(Transcript.self, from: Data(contentsOf: folder.appendingPathComponent("transcript.json")))
    }
}

extension Library {
    // Which process is working on a take ("pipeline.owner.<take id>" → pid, in the settings table): a take marked
    // "transcribing" by a process that has since died is not running, and one owned by a live process is not ours to redo.
    func pipelineOwner(take id: Int) -> Int32? {
        ((try? setting("pipeline.owner.\(id)")) ?? nil).flatMap { Int32($0) }
    }

    func setPipelineOwner(_ pid: Int32?, take id: Int) {
        try? setSetting("pipeline.owner.\(id)", pid.map(String.init))
    }

    static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Marks as "interrupted" the takes left queued or running by a process that no longer exists (a killed CLI or
    /// `snatch mcp`). Unlike `markInterruptedPipelines` it leaves alone what a live process is working on. Returns how many.
    @discardableResult
    public func markAbandonedPipelines() -> Int {
        var n = 0
        for row in (try? db.query("SELECT key, value FROM settings WHERE key LIKE 'pipeline.owner.%'")) ?? [] {
            guard let key = row["key"]?.text, let id = Int(key.dropFirst("pipeline.owner.".count)) else { continue }
            let pid = row["value"]?.text.flatMap { Int32($0) }
            let take = (try? take(id: id)) ?? nil
            // Our own pid on a take this process is not working on: a recycled pid.
            let ours = pid == getpid() && take.map { PostTakePipeline.isBusyAnywhere($0.folder) } == true
            if let pid, ours || (pid != getpid() && Self.isAlive(pid)) { continue }
            if let take, PipelineStatus.running.contains(take.pipeline ?? "") {
                try? setPipeline(PipelineStatus.interrupted, take: id)
                n += 1
            }
            try? setSetting(key, nil)
        }
        return n
    }

    /// Builds before the Google key moved to a header stored "failed: …?key=…" as a take's status: clean those rows.
    func scrubStoredFailures() {
        for row in (try? db.query("SELECT id, pipeline FROM takes WHERE pipeline LIKE 'failed:%'")) ?? [] {
            guard let id = row["id"]?.int, let old = row["pipeline"]?.text else { continue }
            let new = Redact.text(old)
            if new != old { try? setPipeline(new, take: id) }
        }
    }
}
