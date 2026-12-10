import Foundation

/// A take's timeline split into attempts, flubs, chatter and silence, for navigation: the files are never cut.
/// Same idea as the multicam-take-assembly Resolve workflow: the last complete, clean attempt at a line is "good";
/// earlier attempts, false starts and broken endings are "alt"; setup talk and redo lines are "chatter".
public struct TakeSegments: Codable, Sendable, Equatable {
    public struct Segment: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable, CaseIterable { case good, alt, chatter, silence }
        public var start: Double
        public var end: Double
        public var kind: Kind
        public var label: String
        /// Attempts at the same line share a beat number.
        public var beat: Int?
    }
    /// The model that made them ("anthropic", "xai", …) or "heuristic".
    public var method: String
    public var createdAt = Date()
    public var segments: [Segment]

    static let file = "segments.json"

    public static func load(_ folder: URL) -> TakeSegments? {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: folder.appendingPathComponent(file))).flatMap { try? dec.decode(TakeSegments.self, from: $0) }
    }

    public func write(to folder: URL) throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: folder.appendingPathComponent(Self.file), options: .atomic)
    }
}

public enum Segmenter {
    /// Splits a transcript into segments: with a text model when one is available, else from word timings alone.
    public static func segment(_ t: Transcript, duration: Double?, model: (any Summarizer)?) async -> TakeSegments {
        let total = duration ?? t.durationSeconds ?? t.words.last?.end ?? 0
        let words = cleaned(t.words)
        guard !words.isEmpty else {
            return TakeSegments(method: "heuristic", segments: total > 0 ? [.init(start: 0, end: total, kind: .silence, label: "No dialogue")] : [])
        }
        if let model, let raw = try? await model.complete(system: prompt, user: lines(words)), let parsed = parse(raw), !parsed.isEmpty {
            return TakeSegments(method: model.name, segments: finish(parsed, words: words, total: total))
        }
        return TakeSegments(method: "heuristic", segments: finish(heuristic(words), words: words, total: total))
    }

    // MARK: Model

    static let prompt = """
    You split one raw video-recording take into segments so the editor can jump between attempts. \
    The transcript lists phrases as [start-end] text, in seconds.

    Kinds:
    - good: the last complete, clean attempt at a line or section. In unscripted talking (no retakes), every on-topic stretch is good.
    - alt: an earlier attempt at the same line, a false start, a flubbed or broken ending, or an alternate version.
    - chatter: setup talk, checking the recording, talking to someone off camera, and redo lines ("let me do that again", "one more time").

    Rules:
    - Group repeated attempts at the same line into one beat (give them the same beat number); the last clean one is good.
    - Listen for the speaker's own verdicts ("that's good", "that was bad", "one more").
    - Ignore filler a speech model invents in silence ("Thank you.", a lone "so" or "you").
    - Segments must not overlap; leave silence out (gaps are filled in later).
    - label: 2–8 words saying what the segment is ("Opener: $500 Skylight", "False start", "Checking audio").

    Reply with JSON only, no Markdown:
    {"segments":[{"start":12.3,"end":25.0,"kind":"good","label":"…","beat":1}]}
    """

    /// Phrases split at pauses and sentence ends, with times: compact and easy for a model to cite.
    static func lines(_ words: [Transcript.Word]) -> String {
        var out: [String] = []
        var cur: [Transcript.Word] = []
        func flush() {
            guard let a = cur.first, let b = cur.last else { return }
            out.append(String(format: "[%.2f-%.2f] ", a.start, b.end) + cur.map(\.text).joined(separator: " "))
            cur = []
        }
        for w in words {
            if let last = cur.last, w.start - last.end > 0.7 || cur.count >= 25 { flush() }
            cur.append(w)
            if w.text.hasSuffix(".") || w.text.hasSuffix("?") || w.text.hasSuffix("!") { flush() }
        }
        flush()
        return out.joined(separator: "\n")
    }

    static func parse(_ raw: String) -> [TakeSegments.Segment]? {
        guard let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b,
              let o = try? JSONSerialization.jsonObject(with: Data(raw[a...b].utf8)) as? [String: Any],
              let list = o["segments"] as? [[String: Any]] else { return nil }
        return list.compactMap { d in
            guard let s = (d["start"] as? NSNumber)?.doubleValue, let e = (d["end"] as? NSNumber)?.doubleValue, e > s else { return nil }
            let kind = (d["kind"] as? String).flatMap(TakeSegments.Segment.Kind.init(rawValue:)) ?? .good
            return .init(start: s, end: e, kind: kind, label: (d["label"] as? String ?? "").trimmingCharacters(in: .whitespaces),
                         beat: (d["beat"] as? NSNumber)?.intValue)
        }
    }

    // MARK: Heuristic (no model)

    static let restartPhrases = ["let me do that again", "let me try that again", "one more time", "take two", "start over",
                                 "let me start again", "let's do that again", "do that again", "try that again", "from the top"]

    /// Utterances split at pauses over 2.5 s. Restart phrases are chatter; an utterance whose opening words come back
    /// later is an earlier attempt (alt); everything else is good.
    static func heuristic(_ words: [Transcript.Word]) -> [TakeSegments.Segment] {
        var utterances: [[Transcript.Word]] = []
        for w in words {
            if let last = utterances.last?.last, w.start - last.end <= 2.5 { utterances[utterances.count - 1].append(w) }
            else { utterances.append([w]) }
        }
        func norm(_ ws: ArraySlice<Transcript.Word>) -> String {
            ws.map { $0.text.lowercased().filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty }.joined(separator: " ")
        }
        let openings = utterances.map { norm($0.prefix(5)) }
        var beats: [String: Int] = [:]
        return utterances.enumerated().map { i, u in
            let text = norm(u[...])
            let opening = openings[i]
            let repeatsLater = opening.split(separator: " ").count >= 3 && openings[(i + 1)...].contains(opening)
            let isRestart = restartPhrases.contains { text.contains($0) } && u.count <= 12
            let beat: Int? = opening.split(separator: " ").count >= 3 && openings.filter({ $0 == opening }).count > 1
                ? { if let b = beats[opening] { return b }; let b = beats.count + 1; beats[opening] = b; return b }() : nil
            let kind: TakeSegments.Segment.Kind = isRestart ? .chatter : repeatsLater ? .alt : .good
            let preview = u.prefix(6).map(\.text).joined(separator: " ")
            let label = isRestart ? "Restart" : (repeatsLater ? "Earlier attempt: " : "") + preview + (u.count > 6 ? "…" : "")
            return .init(start: u.first!.start, end: u.last!.end, kind: kind, label: label, beat: beat)
        }
    }

    // MARK: Clean-up

    /// Whisper-style filler in silence: an isolated "Thank you." or "you" (3 s of quiet on both sides).
    static func cleaned(_ words: [Transcript.Word]) -> [Transcript.Word] {
        let filler: Set<String> = ["thank you", "thanks for watching", "you", "so", "im sorry", "all right", "thanks"]
        var groups: [[Transcript.Word]] = []
        for w in words {
            if let last = groups.last?.last, w.start - last.end < 3 { groups[groups.count - 1].append(w) } else { groups.append([w]) }
        }
        return groups.filter { g in
            let text = g.map { $0.text.lowercased().filter { $0.isLetter || $0 == " " } }.joined(separator: " ")
                .split(separator: " ").joined(separator: " ")
            return !(g.count <= 4 && filler.contains(text))
        }.flatMap { $0 }
    }

    /// Sort, pad (0.25 s before the first word, 0.35 s after the last), clamp, remove overlaps, and fill gaps
    /// longer than 3 s with "No dialogue".
    static func finish(_ input: [TakeSegments.Segment], words: [Transcript.Word], total: Double) -> [TakeSegments.Segment] {
        let end = max(total, words.last?.end ?? 0)
        var segs = input.sorted { $0.start < $1.start }.map { s -> TakeSegments.Segment in
            var s = s
            s.start = max(0, s.start - 0.25); s.end = min(end, s.end + 0.35)
            return s
        }.filter { $0.end > $0.start }
        for i in segs.indices.dropFirst() where segs[i].start < segs[i - 1].end {
            let mid = (segs[i].start + segs[i - 1].end) / 2
            segs[i - 1].end = mid; segs[i].start = mid
        }
        var out: [TakeSegments.Segment] = []
        var cursor = 0.0
        for s in segs where s.end > s.start {
            if s.start - cursor > 3 { out.append(.init(start: cursor, end: s.start, kind: .silence, label: "No dialogue")) }
            out.append(s)
            cursor = s.end
        }
        if end - cursor > 3 { out.append(.init(start: cursor, end: end, kind: .silence, label: "No dialogue")) }
        return out
    }
}
