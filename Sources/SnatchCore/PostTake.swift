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
/// xAI is used when a key is configured (PLAN decision); otherwise Apple's on-device models, so it always works offline.
public final class PostTakePipeline: @unchecked Sendable {
    let library: Library
    /// Language code for transcription; defaults to the Mac's language.
    public var language: String? = Locale.current.language.languageCode?.identifier ?? "en"

    /// Stand-ins for the configured providers (tests: no Keychain, no network).
    var providers: (transcriber: any TranscriptionProvider, summarizer: (any Summarizer)?)?

    public init(library: Library) {
        self.library = library
        library.scrubStoredFailures()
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

    public struct Output: Codable, Sendable {
        public var take: Int
        public var provider: String
        public var words: Int
        public var summaryProvider: String?
        public var summaryError: String?
        public var segments: Int?
    }

    @discardableResult
    public func process(_ take: TakeRecord, provider: String? = nil, summary summaryPref: String? = nil) async throws -> Output {
        let folder = URL(fileURLWithPath: take.folder)
        do {
            try library.setPipeline(PipelineStatus.transcribing, take: take.id)
            let audio = try Self.speechAudio(in: folder)
            let transcriber = try providers?.transcriber ?? Self.transcriber(provider, library: library)
            let summarizer = { [self] in providers.map(\.summarizer) ?? Self.summarizer(summaryPref, library: library) }
            let transcript = try await transcriber.transcribe(audio, language: language)
            try transcript.write(to: folder)
            var out = Output(take: take.number, provider: transcript.provider, words: transcript.words.count)

            var summary: String?
            // A near-silent take (room tone, a stray "you") has nothing to summarise.
            if transcript.words.count >= 5 || (transcript.words.isEmpty && transcript.text.split(separator: " ").count >= 5),
               let s = summarizer() {
                try library.setPipeline(PipelineStatus.summarizing, take: take.id)
                let project = (try? library.project(id: take.projectID))?.name ?? ""
                let context = String(format: "Project: %@. Take %03d, %.0f seconds.", project, take.number, take.durationSeconds ?? 0)
                do {
                    summary = SummaryPrompt.markdown(fromReply: try await s.summarize(transcript, context: context))
                    try summary!.write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
                    out.summaryProvider = s.name
                } catch { out.summaryError = Redact.describe(error) }
            }
            // A summary left from an earlier run describes the old transcript.
            if summary == nil { try? FileManager.default.removeItem(at: folder.appendingPathComponent("summary.md")) }
            try library.saveTranscript(transcript, summary: summary, take: take.id)

            // Attempts, flubs and chatter for the scrub bar (never fatal: a take without segments is still fine).
            try library.setPipeline(PipelineStatus.segmenting, take: take.id)
            let segs = await Segmenter.segment(transcript, duration: take.durationSeconds, model: summarizer())
            try? segs.write(to: folder)
            out.segments = segs.segments.count
            let silent = transcript.words.isEmpty && transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            try library.setPipeline(silent ? PipelineStatus.noSpeech : PipelineStatus.done, take: take.id)
            return out
        } catch {
            // The status is shown in the app and returned by MCP's list_takes, and callers print what is thrown:
            // neither may carry a key or a request URL.
            try? library.setPipeline(PipelineStatus.failedPrefix + Redact.describe(error), take: take.id)
            throw Redact.sanitized(error)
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
        let samples = try ExternalSync.monoSamples(clip, rate: 16_000)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        do {
            let f = try AVAudioFile(forWriting: wav, settings: fmt.settings)
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(max(1, samples.count)))!
            b.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { if let base = $0.baseAddress { b.floatChannelData![0].update(from: base, count: samples.count) } }
            try f.write(from: b)
        }
        var t = try await Self.transcriber(nil, library: library).transcribe(wav, language: language)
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
    /// Builds before the Google key moved to a header stored "failed: …?key=…" as a take's status: clean those rows.
    func scrubStoredFailures() {
        for row in (try? db.query("SELECT id, pipeline FROM takes WHERE pipeline LIKE 'failed:%'")) ?? [] {
            guard let id = row["id"]?.int, let old = row["pipeline"]?.text else { continue }
            let new = Redact.text(old)
            if new != old { try? setPipeline(new, take: id) }
        }
    }
}
