import Foundation

/// After a take: transcribe the mic (word level), write transcript.json/.srt/.txt, summarise to summary.md, index for search.
/// xAI is used when a key is configured (PLAN decision); otherwise Apple's on-device models, so it always works offline.
public final class PostTakePipeline: @unchecked Sendable {
    let library: Library
    /// Language code for transcription; defaults to the Mac's language.
    public var language: String? = Locale.current.language.languageCode?.identifier ?? "en"

    public init(library: Library) { self.library = library }

    public static func transcriber(_ preference: String? = nil) throws -> any TranscriptionProvider {
        switch preference ?? (Credentials.xaiKey != nil ? "xai" : "apple") {
        case "xai":
            guard let key = Credentials.xaiKey else { throw SnatchError.permission("no xAI key: add one in Snatch Cam › Settings (⌘,), run `snatch config xai-key KEY`, or set XAI_API_KEY") }
            return XAITranscriber(key: key)
        case "apple": return AppleTranscriber()
        case let other: throw SnatchError.capture("unknown transcription provider \(other) (xai, apple)")
        }
    }

    public static func summarizer(_ preference: String? = nil) -> (any Summarizer)? {
        switch preference ?? (Credentials.xaiKey != nil ? "xai" : "apple") {
        case "xai": return Credentials.xaiKey.map { XAISummarizer(key: $0) }
        case "apple": return AppleSummarizer.isAvailable ? AppleSummarizer() : nil
        default: return nil
        }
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
    }

    @discardableResult
    public func process(_ take: TakeRecord, provider: String? = nil, summary summaryPref: String? = nil) async throws -> Output {
        let folder = URL(fileURLWithPath: take.folder)
        do {
            try library.setPipeline("transcribing", take: take.id)
            let audio = try Self.speechAudio(in: folder)
            let transcript = try await Self.transcriber(provider).transcribe(audio, language: language)
            try transcript.write(to: folder)
            var out = Output(take: take.number, provider: transcript.provider, words: transcript.words.count)

            var summary: String?
            // A near-silent take (room tone, a stray "you") has nothing to summarise.
            if transcript.words.count >= 5 || (transcript.words.isEmpty && transcript.text.split(separator: " ").count >= 5),
               let s = Self.summarizer(summaryPref) {
                try library.setPipeline("summarizing", take: take.id)
                let project = (try? library.project(id: take.projectID))?.name ?? ""
                let context = String(format: "Project: %@. Take %03d, %.0f seconds.", project, take.number, take.durationSeconds ?? 0)
                do {
                    summary = try await s.summarize(transcript, context: context)
                    try summary!.write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
                    out.summaryProvider = s.name
                } catch { out.summaryError = "\(error)" }
            }
            try library.saveTranscript(transcript, summary: summary, take: take.id)
            try library.setPipeline("done", take: take.id)
            return out
        } catch {
            try? library.setPipeline("failed: \(error)", take: take.id)
            throw error
        }
    }
}

extension Transcript {
    public static func load(_ folder: URL) throws -> Transcript {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try dec.decode(Transcript.self, from: Data(contentsOf: folder.appendingPathComponent("transcript.json")))
    }
}
