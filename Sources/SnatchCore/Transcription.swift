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

public protocol Summarizer: Sendable {
    var name: String { get }
    func summarize(_ transcript: Transcript, context: String) async throws -> String
}

// MARK: - Credentials

/// The xAI key: XAI_API_KEY in the environment, else the login Keychain (set in Settings ⌘, or with `snatch config xai-key`).
public enum Credentials {
    static let service = "Snatch Cam xAI API key"

    public static var xaiKey: String? {
        if let k = ProcessInfo.processInfo.environment["XAI_API_KEY"], !k.isEmpty { return k }
        if let k = read(service) { return k }
        // Saved before the rename ("Recorder"): move it to the new item.
        if let k = read(legacyService) {
            try? setXAIKey(k)
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: legacyService] as CFDictionary)
            return k
        }
        return nil
    }
    static let legacyService = "Recorder xAI API key"

    static func read(_ service: String) -> String? {
        var out: CFTypeRef?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    public static func setXAIKey(_ key: String?) throws {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(base as CFDictionary)
        guard let key, !key.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(key.utf8)
        let st = SecItemAdd(add as CFDictionary, nil)
        guard st == errSecSuccess else { throw SnatchError.permission("keychain \(st)") }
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

        let boundary = "recorder-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        if let language {
            field("language", language)
            field("format", "true")  // numbers, punctuation; requires language
        }
        for k in keyterms.prefix(100) { field("keyterm", String(k.prefix(50))) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.flac\"\r\nContent-Type: audio/flac\r\n\r\n".utf8))
        body.append(try Data(contentsOf: flac))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: URL(string: "https://api.x.ai/v1/stt")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, resp) = try await URLSession.shared.upload(for: req, from: body)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw SnatchError.writer("xAI stt HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0): \(String(decoding: data.prefix(500), as: UTF8.self))")
        }
        struct R: Decodable {
            struct W: Decodable { var text: String; var start: Double; var end: Double; var speaker: Int? }
            var text: String; var language: String?; var duration: Double?; var words: [W]?
        }
        let r = try JSONDecoder().decode(R.self, from: data)
        return Transcript(provider: name, language: r.language, durationSeconds: r.duration, source: audio.lastPathComponent, text: r.text,
                          words: (r.words ?? []).map { .init(text: $0.text, start: $0.start, end: $0.end, speaker: $0.speaker) })
    }
}

/// Grok chat completions for the take summary.
public struct XAISummarizer: Summarizer {
    public let name = "xai"
    let key: String
    let model: String
    public init(key: String, model: String = ProcessInfo.processInfo.environment["SNATCH_XAI_MODEL"] ?? "grok-4") {
        self.key = key; self.model = model
    }

    public func summarize(_ transcript: Transcript, context: String) async throws -> String {
        var req = URLRequest(url: URL(string: "https://api.x.ai/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": model, "messages": [
            ["role": "system", "content": SummaryPrompt.instructions],
            ["role": "user", "content": SummaryPrompt.prompt(transcript, context: context)],
        ]]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = ((obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String else {
            throw SnatchError.writer("xAI chat HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0): \(String(decoding: data.prefix(500), as: UTF8.self))")
        }
        return msg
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

    public func summarize(_ transcript: Transcript, context: String) async throws -> String {
        guard Self.isAvailable else { throw SnatchError.notFound("Apple Intelligence is not available") }
        let session = LanguageModelSession(instructions: SummaryPrompt.instructions)
        // The on-device model has a small context window: keep the transcript to roughly 12k characters.
        var t = transcript
        if t.text.count > 12_000 { t.text = String(t.text.prefix(6_000)) + "\n…\n" + String(t.text.suffix(6_000)) }
        return try await session.respond(to: SummaryPrompt.prompt(t, context: context)).content
    }
}

enum SummaryPrompt {
    static let instructions = """
    You summarise raw video-recording takes so the person who recorded them can triage takes quickly. \
    Be brief and concrete, and only report what is in the transcript.

    Reply in Markdown using exactly this template:

    ## Summary
    <one to three sentences on what was said>

    ## Topics
    - <topic>   (at most six bullets)

    ## Take notes
    - 0:12 — <a restart, false start, "let me do that again", or the take ending mid-sentence>

    If there are no take notes, write the single line "Clean take." under Take notes instead of bullets. \
    Never write "Clean take." when there are take notes.
    """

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
        while !done {
            let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 16_384)!
            var err: NSError?
            let status = converter.convert(to: outBuf, error: &err) { _, st in
                do {
                    try input.read(into: inBuf)
                    if inBuf.frameLength == 0 { st.pointee = .endOfStream; return nil }
                    st.pointee = .haveData
                    return inBuf
                } catch { st.pointee = .endOfStream; return nil }
            }
            if let err { throw err }
            if outBuf.frameLength > 0 { try output.write(from: outBuf) }
            if status == .endOfStream || status == .error { done = true }
        }
    }
}

// MARK: - Output files

extension Transcript {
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
