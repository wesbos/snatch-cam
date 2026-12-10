import AVFoundation
import Foundation
import FoundationModels
import Security
import Speech

/// Word-level transcript of a take. Times are seconds from the take's t0 (every file starts at t0).
public struct Transcript: Codable, Sendable {
    public struct Word: Codable, Sendable {
        public var text: String
        public var start: Double
        public var end: Double
        public var speaker: Int?
    }
    public var provider: String
    public var language: String?
    public var durationSeconds: Double?
    public var source: String
    public var text: String
    public var words: [Word]
    public var createdAt = Date()
}

public protocol TranscriptionProvider: Sendable {
    var name: String { get }
    func transcribe(_ audio: URL, language: String?) async throws -> Transcript
}

/// A text model used after a take: titles now, take segmentation too. `complete` is one system + user prompt → text.
public protocol Summarizer: Sendable {
    var name: String { get }
    func complete(system: String, user: String) async throws -> String
}

extension Summarizer {
    public func summarize(_ transcript: Transcript, context: String) async throws -> String {
        try await complete(system: SummaryPrompt.instructions, user: SummaryPrompt.prompt(transcript, context: context))
    }
}

// MARK: - xAI

/// xAI speech-to-text: POST https://api.x.ai/v1/stt (multipart; `file` must be the last field; ≤ 500 MB).
/// Audio is sent as 16 kHz mono FLAC (~60 MB per hour), well under the limit and lossless for speech.
public struct XAITranscriber: TranscriptionProvider {
    public let name = "xai"
    let key: String
    var keyterms: [String] = []
    public init(key: String, keyterms: [String] = []) { self.key = key; self.keyterms = keyterms }

    public func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        let flac = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        defer { try? FileManager.default.removeItem(at: flac) }
        try AudioPrep.speechFLAC(from: audio, to: flac)

        var form = HTTP.Multipart()
        if let language {
            form.field("language", language)
            form.field("format", "true")  // numbers, punctuation; requires language
        }
        for k in keyterms.prefix(100) { form.field("keyterm", String(k.prefix(50))) }
        form.file("file", filename: "audio.flac", type: "audio/flac", url: flac)  // last, as the API wants

        var req = URLRequest(url: URL(string: "https://api.x.ai/v1/stt")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let data = try await form.send(req, "xAI stt")
        struct R: Decodable {
            struct W: Decodable { var text: String; var start: Double; var end: Double; var speaker: Int? }
            var text: String; var language: String?; var duration: Double?; var words: [W]?
        }
        let r = try JSONDecoder().decode(R.self, from: data)
        return Transcript(provider: name, language: r.language, durationSeconds: r.duration, source: audio.lastPathComponent, text: r.text,
                          words: (r.words ?? []).map { .init(text: $0.text, start: $0.start, end: $0.end, speaker: $0.speaker) })
    }
}

// MARK: - Apple on-device

/// On-device transcription with SpeechAnalyzer (macOS 26). No network, no key; English and other installed locales.
public struct AppleTranscriber: TranscriptionProvider {
    public let name = "apple"
    public init() {}

    public func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        // A bare language code ("en") means "this Mac's variant of it" (en_CA, not whatever en maps to first).
        let current = Locale.current
        let wanted = language.map { $0 == current.language.languageCode?.identifier ? current : Locale(identifier: $0) } ?? current
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw SnatchError.notFound("on-device transcription does not support \(wanted.identifier)")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        let file = try AVAudioFile(forReading: audio)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collect = Task {
            var words: [Transcript.Word] = []
            var text = ""
            for try await result in transcriber.results {
                text += String(result.text.characters)
                for run in result.text.runs {
                    guard let range = run.audioTimeRange else { continue }
                    let w = String(result.text[run.range].characters).trimmingCharacters(in: .whitespaces)
                    guard !w.isEmpty else { continue }
                    words.append(.init(text: w, start: range.start.seconds, end: range.end.seconds))
                }
            }
            return (text, words)
        }
        try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
        let (text, words) = try await collect.value
        return Transcript(provider: name, language: locale.identifier, durationSeconds: Double(file.length) / file.processingFormat.sampleRate,
                          source: audio.lastPathComponent, text: text.trimmingCharacters(in: .whitespacesAndNewlines), words: words)
    }
}

/// On-device summary with Apple's Foundation Models (when Apple Intelligence is on).
public struct AppleSummarizer: Summarizer {
    public let name = "apple"
    public init() {}
    public static var isAvailable: Bool { SystemLanguageModel.default.availability == .available }

    public func complete(system: String, user: String) async throws -> String {
        guard Self.isAvailable else { throw SnatchError.notFound("Apple Intelligence is not available") }
        let session = LanguageModelSession(instructions: system)
        // The on-device model has a small context window: keep the prompt to roughly 12k characters.
        let u = user.count > 12_000 ? String(user.prefix(6_000)) + "\n…\n" + String(user.suffix(6_000)) : user
        return try await session.respond(to: u).content
    }
}

/// Reading summary.md files.
public enum SummaryText {
    /// The "## Title" section's text, if the summary has one.
    public static func title(_ md: String) -> String? {
        section("Title", md).flatMap { $0.split(separator: "\n").first.map(String.init) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"“”.*#")) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The summary without its title section (the title is shown elsewhere).
    public static func body(_ md: String) -> String {
        guard let r = md.range(of: "## Title") else { return md }
        let rest = md[r.upperBound...]
        guard let next = rest.range(of: "\n## ") else { return md }
        return String(md[..<r.lowerBound]) + String(rest[rest.index(after: next.lowerBound)...])
    }

    /// First sentence of the "## Summary" section (or the first plain line), for summaries written before titles.
    public static func firstSentence(_ md: String) -> String? {
        let text = section("Summary", md) ?? md.split(separator: "\n").first { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init)
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        if let end = t.firstIndex(where: { ".!?".contains($0) }) { return String(t[...end]) }
        return t
    }

    static func section(_ name: String, _ md: String) -> String? {
        guard let r = md.range(of: "## \(name)") else { return nil }
        let rest = md[r.upperBound...]
        let end = rest.range(of: "\n## ")?.lowerBound ?? rest.endIndex
        let t = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

enum SummaryPrompt {
    /// Only a title: the take list shows it, and that's all a take needs (#11).
    static let instructions = """
    You name raw video-recording takes so the person who recorded them can find them in a list. \
    Reply with a title of 3 to 7 words naming what was said or done in the take. \
    Use only what is in the transcript. Reply with the title alone: no quotes, no Markdown, no trailing period.
    """

    /// summary.md holds "## Title" + the title, so older files with a full summary still parse.
    static func markdown(fromReply reply: String) -> String {
        let line = reply.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? reply
        let title = line.trimmingCharacters(in: CharacterSet(charactersIn: " \"“”.*#:"))
        return "## Title\n\(title)\n"
    }

    static func prompt(_ t: Transcript, context: String) -> String {
        // Give coarse timestamps every ~10 s so the model can cite them.
        var lines: [String] = []
        var bucket = -1
        var cur = ""
        for w in t.words {
            let b = Int(w.start / 10)
            if b != bucket {
                if !cur.isEmpty { lines.append(cur) }
                bucket = b
                cur = String(format: "[%d:%02d] ", Int(w.start) / 60, Int(w.start) % 60)
            }
            cur += w.text + " "
        }
        if !cur.isEmpty { lines.append(cur) }
        let body = t.words.isEmpty ? t.text : lines.joined(separator: "\n")
        return "\(context)\nTranscript:\n\(body)"
    }
}

// MARK: - Audio prep

enum AudioPrep {
    static func seconds(of audio: URL) -> Double? {
        (try? AVAudioFile(forReading: audio)).map { Double($0.length) / $0.processingFormat.sampleRate }
    }

    /// The audio as consecutive 16 kHz mono FLAC files of at most `seconds` each, with each chunk's start offset.
    static func speechFLACChunks(from src: URL, seconds: Double, in dir: URL) throws -> [(url: URL, offset: Double, duration: Double)] {
        let whole = dir.appendingPathComponent("all.flac")
        try speechFLAC(from: src, to: whole)
        let input = try AVAudioFile(forReading: whole)
        let rate = input.processingFormat.sampleRate
        let perChunk = AVAudioFrameCount(seconds * rate)
        if input.length <= AVAudioFramePosition(perChunk) { return [(whole, 0, Double(input.length) / rate)] }
        var out: [(URL, Double, Double)] = []
        let buf = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: perChunk)!
        var i = 0
        while input.framePosition < input.length {
            let start = input.framePosition
            let offset = Double(start) / rate
            try input.read(into: buf, frameCount: perChunk)
            if buf.frameLength == 0 { break }
            // Not the last chunk: end it in a pause, not at whatever sample the limit falls on (a word cut in two
            // is lost or heard twice), and start the next one there.
            if input.framePosition < input.length, let cut = quietCut(buf, rate: rate, within: min(15, seconds / 4)) {
                buf.frameLength = cut
                input.framePosition = start + AVAudioFramePosition(cut)
            }
            let url = dir.appendingPathComponent("chunk-\(i).flac")
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buf)
            out.append((url, offset, Double(buf.frameLength) / rate))
            i += 1
        }
        return out
    }

    /// Where to end a chunk: the middle of the quietest 0.2 s in its last `within` seconds, or nil to keep it whole
    /// (when its very end is as quiet as anywhere, e.g. silence).
    static func quietCut(_ buf: AVAudioPCMBuffer, rate: Double, within: Double) -> AVAudioFrameCount? {
        let hop = Int(rate * 0.02), n = Int(buf.frameLength), span = 10
        guard let x = buf.floatChannelData?[0], hop > 0, n > hop * span * 4 else { return nil }
        let hops = min(Int(within * rate) / hop, n / hop / 2), first = n - hops * hop
        guard hops > span else { return nil }
        var energy = [Float](repeating: 0, count: hops)
        for h in 0..<hops {
            var sum: Float = 0
            for j in 0..<hop { let v = x[first + h * hop + j]; sum += v * v }
            energy[h] = sum
        }
        var window = energy[0..<span].reduce(0, +), best = window, at = 0
        for h in 1...(hops - span) {
            window += energy[h + span - 1] - energy[h - 1]
            if window <= best { best = window; at = h }  // the latest of equals: longer chunks, fewer requests
        }
        return at == hops - span ? nil : AVAudioFrameCount(first + (at + span / 2) * hop)
    }

    /// Any audio file → 16 kHz mono FLAC (speech bandwidth, lossless).
    static func speechFLAC(from src: URL, to dst: URL) throws {
        let input = try AVAudioFile(forReading: src)
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let output = try AVAudioFile(forWriting: dst, settings: [
            AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let converter = AVAudioConverter(from: input.processingFormat, to: outFormat) else { throw SnatchError.writer("audio converter") }
        let inBuf = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 48_000)!
        var done = false
        var readError: Error?
        while !done {
            let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 16_384)!
            var err: NSError?
            let status = converter.convert(to: outBuf, error: &err) { _, st in
                // Reading at the end throws (eofErr) like any other failure: only the position tells them apart.
                if input.framePosition >= input.length { st.pointee = .endOfStream; return nil }
                do {
                    try input.read(into: inBuf)
                    if inBuf.frameLength == 0 { st.pointee = .endOfStream; return nil }
                    st.pointee = .haveData
                    return inBuf
                } catch { readError = error; st.pointee = .endOfStream; return nil }
            }
            // A file that can't be read to its end is an error, not a short take with a short transcript.
            if let readError { throw SnatchError.writer("can't read \(src.lastPathComponent) past \(Int(Double(input.framePosition) / input.processingFormat.sampleRate)) s: \(readError.localizedDescription)") }
            if let err { throw err }
            if outBuf.frameLength > 0 { try output.write(from: outBuf) }
            if status == .endOfStream || status == .error { done = true }
        }
    }
}

// MARK: - Output files

extension Transcript {
    /// A provider that returned text but no timings at all: the words spread evenly over the take. Coarse, but the
    /// take then has segments, subtitles and click-to-seek instead of one "No dialogue" block.
    func withCoarseWords(duration: Double?) -> Transcript {
        guard words.isEmpty, let d = duration ?? durationSeconds, d > 0 else { return self }
        var t = self
        t.words = Transcript.words(fromSegments: [(text, 0, d)])
        return t
    }

    /// Writes transcript.json, transcript.srt and transcript.txt into the take folder.
    public func write(to folder: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: folder.appendingPathComponent("transcript.json"), options: .atomic)
        try srt().write(to: folder.appendingPathComponent("transcript.srt"), atomically: true, encoding: .utf8)
        try (text + "\n").write(to: folder.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
    }

    /// Subtitle cues of at most ~42 characters / 3.5 s, breaking early at sentence ends and pauses.
    public func srt() -> String {
        func ts(_ s: Double) -> String {
            let ms = Int((s * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        var cues: [(Double, Double, String)] = []
        var cur: [Word] = []
        func flush() {
            guard let a = cur.first, let b = cur.last else { return }
            cues.append((a.start, b.end, cur.map(\.text).joined(separator: " ")))
            cur = []
        }
        for w in words {
            if let last = cur.last {
                let len = cur.map(\.text.count).reduce(0, +) + cur.count + w.text.count
                if len > 42 || w.end - cur[0].start > 3.5 || w.start - last.end > 0.7 { flush() }
            }
            cur.append(w)
            if w.text.hasSuffix(".") || w.text.hasSuffix("?") || w.text.hasSuffix("!") { flush() }
        }
        flush()
        return cues.enumerated().map { i, c in "\(i + 1)\n\(ts(c.0)) --> \(ts(c.1))\n\(c.2)\n" }.joined(separator: "\n")
    }
}
