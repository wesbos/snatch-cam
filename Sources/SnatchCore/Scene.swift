import Foundation

/// One thing a scene records: a display, camera, microphone or system audio, written to its own file.
/// Video outputs list which audio outputs are embedded in their movie (`audio`), so each movie plays in sync on its own.
public struct SceneOutput: Codable, Sendable, Identifiable, Equatable {
    /// Stable identity within the scene (survives renames; audio links use it).
    public var key: String
    public var source: SourceInfo
    /// File name without extension, unique within the scene.
    public var name: String
    // Video settings (displays and cameras).
    public var codec: VideoCodec = .hevc
    public var bitrate: Int
    // Display-only settings.
    public var fps: Int32 = 30
    /// Exact output size [w, h]; nil = native scaled to `maxLongEdge`.
    public var size: [Int]?
    public var maxLongEdge: Int? = 3840
    public var tenBit = true
    /// Keys of the audio outputs embedded in this movie (video outputs only). Empty = a silent movie.
    public var audio: [String] = []

    public var kind: SourceKind { source.kind }
    public var isVideo: Bool { kind == .display || kind == .camera }
    public var isAudio: Bool { !isVideo }
    public var id: String { key }

    public init(source: SourceInfo, name: String) {
        key = String(UUID().uuidString.prefix(8)).lowercased()
        self.source = source
        self.name = name
        bitrate = source.kind == .camera ? 45_000_000 : 60_000_000
        tenBit = source.kind == .display
    }

    private enum K: String, CodingKey { case key, source, name, codec, bitrate, fps, size, maxLongEdge, tenBit, audio }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        source = try c.decode(SourceInfo.self, forKey: .source)
        name = try c.decode(String.self, forKey: .name)
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? String(UUID().uuidString.prefix(8)).lowercased()
        codec = try c.decodeIfPresent(VideoCodec.self, forKey: .codec) ?? .hevc
        bitrate = try c.decodeIfPresent(Int.self, forKey: .bitrate) ?? (source.kind == .camera ? 45_000_000 : 60_000_000)
        fps = try c.decodeIfPresent(Int32.self, forKey: .fps) ?? 30
        size = try c.decodeIfPresent([Int].self, forKey: .size)
        maxLongEdge = c.contains(.maxLongEdge) ? try c.decodeIfPresent(Int.self, forKey: .maxLongEdge) : 3840
        tenBit = try c.decodeIfPresent(Bool.self, forKey: .tenBit) ?? (source.kind == .display)
        audio = try c.decodeIfPresent([String].self, forKey: .audio) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(key, forKey: .key)
        try c.encode(source, forKey: .source)
        try c.encode(name, forKey: .name)
        if isVideo {
            try c.encode(codec, forKey: .codec)
            try c.encode(bitrate, forKey: .bitrate)
            try c.encode(audio, forKey: .audio)
        }
        if kind == .display {
            try c.encode(fps, forKey: .fps)
            try c.encodeIfPresent(size, forKey: .size)
            try c.encode(maxLongEdge, forKey: .maxLongEdge)  // null = native, kept explicit
            try c.encode(tenBit, forKey: .tenBit)
        }
    }

    public static func == (a: SceneOutput, b: SceneOutput) -> Bool {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]   // unsorted key order varies between calls
        return (try? enc.encode(a)) == (try? enc.encode(b))
    }

    public var isProRes: Bool { codec == .proresProxy || codec == .proresLT }
}

/// Numbers from outside: CLI flags and MCP tool arguments, which arrive as Int, Double or String. `Int(_: Double)`,
/// `Int32(_:)` and `Duration.seconds(_:)` trap on values like 1e300 or 99999999999, and an agent can send those in the
/// middle of a take. These throw instead, naming the option; nil only when the value is absent.
enum Arg {
    /// Width, height or long edge of a recording.
    static let pixels = 16...16_384

    private static func present(_ v: Any?) -> Any? {
        guard let v, !(v is NSNull) else { return nil }
        return v
    }

    private static func isBool(_ v: Any) -> Bool { CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() }   // `true as? Int` is 1

    static func int(_ value: Any?, _ name: String, _ range: ClosedRange<Int>) throws -> Int? {
        guard let v = present(value) else { return nil }
        var n: Int?
        if isBool(v) { n = nil }
        else if let i = v as? Int { n = i }
        else if let d = v as? Double { n = Int(exactly: d) }
        else if let s = v as? String { n = Int(s.trimmingCharacters(in: .whitespaces)) }
        guard let n else { throw SnatchError.capture("\(name): expected a whole number, got \(v)") }
        guard range.contains(n) else { throw SnatchError.capture("\(name): \(n) is out of range (\(range.lowerBound) to \(range.upperBound))") }
        return n
    }

    static func double(_ value: Any?, _ name: String, _ range: ClosedRange<Double>) throws -> Double? {
        guard let v = present(value) else { return nil }
        guard !isBool(v), let d = (v as? Double) ?? (v as? String).flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) else {
            throw SnatchError.capture("\(name): expected a number, got \(v)")
        }
        // NaN is in no range.
        guard range.contains(d) else { throw SnatchError.capture("\(name): \(d) is out of range (\(range.lowerBound) to \(range.upperBound))") }
        return d
    }
}

/// A saved set of outputs. Stored per project; devices are found again by fingerprint, so a scene keeps working
/// when USB devices move ports or displays are re-plugged.
public struct Scene: Codable, Sendable {
    public var outputs: [SceneOutput] = []

    public init() {}

    public var videos: [SceneOutput] { outputs.filter(\.isVideo) }
    public var audios: [SceneOutput] { outputs.filter(\.isAudio) }
    public func outputs(_ kind: SourceKind) -> [SceneOutput] { outputs.filter { $0.kind == kind } }
    public subscript(key: String) -> SceneOutput? {
        get { outputs.first { $0.key == key } }
        set {
            guard let i = outputs.firstIndex(where: { $0.key == key }) else { return }
            if let newValue { outputs[i] = newValue } else { outputs.remove(at: i) }
        }
    }
    public var hasSystemAudio: Bool { outputs.contains { $0.kind == .systemAudio } }

    // MARK: Editing

    static func baseName(_ kind: SourceKind, index: Int) -> String {
        switch kind {
        case .display: index == 0 ? "SCREEN" : "SCREEN \(index + 1)"
        case .camera: index == 0 ? "TALKING HEAD" : "CAMERA \(index + 1)"
        case .microphone: index == 0 ? "MIC" : "MIC \(index + 1)"
        case .systemAudio: "SYSTEM"
        }
    }

    /// A name not used by another output (file names must differ).
    public func uniqueName(_ wanted: String, excluding key: String? = nil) -> String {
        let taken = Set(outputs.filter { $0.key != key }.map { $0.name.lowercased() })
        if !taken.contains(wanted.lowercased()) { return wanted }
        var n = 2
        while taken.contains("\(wanted) \(n)".lowercased()) { n += 1 }
        return "\(wanted) \(n)"
    }

    /// Adds a source with default settings. New audio goes into every movie; a new movie gets every audio track.
    /// A display that would push the hardware encoder past what it keeps up with starts at 2560 instead of 3840.
    @discardableResult
    public mutating func add(_ source: SourceInfo) -> SceneOutput {
        if source.kind == .systemAudio, let existing = outputs(.systemAudio).first { return existing }
        var o = SceneOutput(source: source, name: uniqueName(Self.baseName(source.kind, index: outputs(source.kind).count)))
        if o.isVideo {
            o.audio = audios.map(\.key)
        } else {
            for i in outputs.indices where outputs[i].isVideo { outputs[i].audio.append(o.key) }
        }
        outputs.append(o)
        if o.kind == .display, encoderLoad > 1, (o.maxLongEdge ?? .max) > 2560 {
            self[o.key]?.maxLongEdge = 2560
            o.maxLongEdge = 2560
        }
        return o
    }

    // MARK: Encoder load

    /// Pixels per second of HEVC/H.264 the M1 Max's media engine kept up with while recording (Dec 2026, this rig):
    /// 3840×2560 + 1440×2560 screens + a 4K camera at 29.97 (≈654 M/s) ran clean; 3840×2560 + 2160×3840 + 4K
    /// (≈793 M/s) fell behind within seconds. ProRes runs on separate engines and isn't counted.
    public static let encoderBudget = 700_000_000.0

    /// The size a display output will be encoded at, from the device's native size.
    public static func encodedSize(_ o: SceneOutput, native: (Int, Int)) -> (Int, Int) {
        if let s = o.size, s.count == 2 { return (s[0], s[1]) }
        let (w, h) = native
        guard let edge = o.maxLongEdge, max(w, h) > edge else { return native }
        let k = Double(edge) / Double(max(w, h))
        return (Int(Double(w) * k), Int(Double(h) * k))
    }

    static func nativeSize(_ detail: String) -> (Int, Int)? {
        let n = detail.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return n.count >= 2 ? (n[0], n[1]) : nil
    }

    /// Estimated share of the hardware encoder these outputs need (1 = at the measured limit).
    public var encoderLoad: Double {
        var px = 0.0
        for o in videos where !o.isProRes {
            guard let native = Self.nativeSize(o.source.detail) else { continue }
            if o.kind == .display {
                let (w, h) = Self.encodedSize(o, native: native)
                px += Double(w * h) * Double(o.fps)
            } else {
                px += Double(native.0 * native.1) * 30   // cameras record their largest mode; assume 30 fps
            }
        }
        return px / Self.encoderBudget
    }

    // MARK: - Disk estimate

    /// Estimated bytes written per second by every output: each movie (video + the audio embedded in it) and each WAV.
    /// Video: the bitrate for HEVC/H.264; ProRes from Apple's published rates, scaled by pixels and fps.
    /// Audio: 48 kHz 24-bit stereo (an upper bound for mono mics).
    public var estimatedBytesPerSecond: Double {
        let pcm = 48_000.0 * 3 * 2
        var bytes = 0.0
        for o in videos {
            bytes += Self.videoBytesPerSecond(o)
            bytes += Double(o.audio.filter { self[$0] != nil }.count) * pcm
        }
        bytes += Double(audios.count) * pcm
        return bytes
    }

    public func estimatedBytes(seconds: Double) -> Double { estimatedBytesPerSecond * seconds }

    /// One output's estimated breakdown, for tooltips: (output name, bytes per second).
    public var estimatedBreakdown: [(name: String, bytesPerSecond: Double)] {
        let pcm = 48_000.0 * 3 * 2
        return outputs.map { o in
            o.isVideo ? (o.name + ".mov", Self.videoBytesPerSecond(o) + Double(o.audio.filter { self[$0] != nil }.count) * pcm)
                      : (o.name + ".wav", pcm)
        }
    }

    static func videoBytesPerSecond(_ o: SceneOutput) -> Double {
        guard o.isProRes else { return Double(o.bitrate) / 8 }
        let native = nativeSize(o.source.detail) ?? (1920, 1080)
        let (w, h) = o.kind == .display ? encodedSize(o, native: native) : native
        let fps = o.kind == .display ? Double(o.fps) : 30
        // Apple's ProRes white paper: 1920×1080 @ 29.97 is 45 Mb/s (Proxy) and 102 Mb/s (LT).
        let bitsPerPixel = (o.codec == .proresProxy ? 45e6 : 102e6) / (1920 * 1080 * 29.97)
        return Double(w * h) * fps * bitsPerPixel / 8
    }

    /// "4.2 GB" style.
    public static func formatBytes(_ b: Double) -> String {
        let f = ByteCountFormatter(); f.countStyle = .file; f.allowedUnits = [.useMB, .useGB, .useTB]
        return f.string(fromByteCount: Int64(b))
    }

    /// The scene as JSON with sorted keys: identical bytes for identical scenes. Plain JSONEncoder output can order
    /// keys differently from one call to the next, which made equal scenes look changed.
    public var fingerprint: Data {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(self)) ?? Data()
    }

    /// Removes an output and every link to it.
    public mutating func remove(_ key: String) {
        outputs.removeAll { $0.key == key }
        for i in outputs.indices { outputs[i].audio.removeAll { $0 == key } }
    }

    public mutating func rename(_ key: String, to wanted: String) {
        let clean = wanted.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        let name = uniqueName(clean, excluding: key)
        self[key]?.name = name
    }

    /// Embeds (or stops embedding) an audio output in a video output.
    public mutating func setEmbedded(_ audioKey: String, in videoKey: String, _ on: Bool) {
        guard var v = self[videoKey], v.isVideo, self[audioKey]?.isAudio == true else { return }
        v.audio.removeAll { $0 == audioKey }
        if on { v.audio.append(audioKey) }
        // Keep the scene's audio order, so track order in files is predictable.
        let order = audios.map(\.key)
        v.audio.sort { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }
        self[videoKey] = v
    }

    // MARK: Decoding (with migration from the one-display/camera/mic format)

    private enum K: String, CodingKey {
        case outputs
        case display, displayName, screenFPS, screenSize, screenMaxLongEdge, screenBitrate, screenTenBit, screenCodec
        case camera, cameraName, cameraBitrate, cameraCodec, mic, micName, systemAudio, systemName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        if let o = try c.decodeIfPresent([SceneOutput].self, forKey: .outputs) { outputs = o; return }
        // Old format: at most one display, camera and mic. The camera movie carried mic + system audio; the screen
        // movie carried the mic. Keep exactly that.
        var mic: SceneOutput?, sys: SceneOutput?
        if let m = try c.decodeIfPresent(SourceInfo.self, forKey: .mic) {
            mic = SceneOutput(source: m, name: try c.decodeIfPresent(String.self, forKey: .micName) ?? "MIC")
        }
        if try c.decodeIfPresent(Bool.self, forKey: .systemAudio) == true {
            sys = SceneOutput(source: SourceCatalog.systemAudio(), name: try c.decodeIfPresent(String.self, forKey: .systemName) ?? "SYSTEM")
        }
        if let d = try c.decodeIfPresent(SourceInfo.self, forKey: .display) {
            var o = SceneOutput(source: d, name: try c.decodeIfPresent(String.self, forKey: .displayName) ?? "SCREEN")
            o.fps = try c.decodeIfPresent(Int32.self, forKey: .screenFPS) ?? 30
            o.size = try c.decodeIfPresent([Int].self, forKey: .screenSize)
            o.maxLongEdge = c.contains(.screenMaxLongEdge) ? try c.decodeIfPresent(Int.self, forKey: .screenMaxLongEdge) : 3840
            o.bitrate = try c.decodeIfPresent(Int.self, forKey: .screenBitrate) ?? 60_000_000
            o.tenBit = try c.decodeIfPresent(Bool.self, forKey: .screenTenBit) ?? true
            o.codec = try c.decodeIfPresent(VideoCodec.self, forKey: .screenCodec) ?? .hevc
            o.audio = [mic?.key].compactMap { $0 }
            outputs.append(o)
        }
        if let cam = try c.decodeIfPresent(SourceInfo.self, forKey: .camera) {
            var o = SceneOutput(source: cam, name: try c.decodeIfPresent(String.self, forKey: .cameraName) ?? "TALKING HEAD")
            o.bitrate = try c.decodeIfPresent(Int.self, forKey: .cameraBitrate) ?? 45_000_000
            o.codec = try c.decodeIfPresent(VideoCodec.self, forKey: .cameraCodec) ?? .hevc
            o.audio = [mic?.key, sys?.key].compactMap { $0 }
            outputs.append(o)
        }
        outputs += [mic, sys].compactMap { $0 }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(outputs, forKey: .outputs)
    }

    // MARK: Summary

    /// Estimated storage per hour (video bitrates + 24-bit 48 kHz audio, in WAVs and embedded copies).
    public var gigabytesPerHour: Double {
        var bps = 0.0
        for v in videos {
            if v.isProRes { bps += v.kind == .camera ? (v.codec == .proresProxy ? 140_000_000 : 300_000_000) : 0 }
            else { bps += Double(v.bitrate) }
            bps += Double(v.audio.count) * 48_000 * 24 * 2
        }
        bps += Double(audios.count) * 48_000 * 24 * 2
        return bps / 8 * 3600 / 1e9
    }

    public var isEmpty: Bool { outputs.isEmpty }

    // MARK: Options (shared by the CLI flags and MCP `update_scene`)

    /// Source values are device names (as `snatch sources` shows them), a list of names (or one string separated by
    /// commas) to record several, or "none". Settings keys apply to every output of that kind; `*_name` renames
    /// the first. `audio_in_video` maps a video output name to the audio output names embedded in it ("none" for
    /// silent). Unknown keys throw, so typos never pass silently.
    public static let optionKeys = ["display", "camera", "mic", "system_audio", "screen_fps", "screen_size", "screen_mbps",
                                    "screen_bit_depth", "screen_codec", "camera_codec", "camera_mbps", "screen_name",
                                    "camera_name", "mic_name", "audio_in_video", "screen_long_edge"]

    public mutating func apply(_ o: [String: Any], catalog: [SourceInfo] = SourceCatalog.all()) throws {
        if let bad = o.keys.first(where: { !Self.optionKeys.contains($0) }) { throw SnatchError.capture("unknown scene option \(bad)") }
        func names(_ v: Any?) -> [String]? {
            if let a = v as? [String] { return a }
            if let s = v as? String { return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            return nil
        }
        func setSources(_ key: String, _ kind: SourceKind) throws {
            guard let qs = names(o[key]) else { return }
            let wanted: [SourceInfo] = try qs.filter { $0 != "none" && !$0.isEmpty }.map { q in
                guard let s = DeviceMatcher.find(q, kind: kind, in: catalog) else { throw SnatchError.notFound("no \(kind.rawValue) matches \"\(q)\"") }
                return s
            }
            // Keep outputs (and their settings) for devices still wanted; add the new ones in the order given.
            let current = resolve(catalog: catalog)
            for out in outputs(kind) where !wanted.contains(where: { $0.id == current[out.key]?.source.id }) { remove(out.key) }
            for s in wanted where !outputs(kind).contains(where: { current[$0.key]?.source.id == s.id }) { add(s) }
        }
        try setSources("display", .display)
        try setSources("camera", .camera)
        try setSources("mic", .microphone)
        if let v = o["system_audio"] as? Bool {
            if v { add(SourceCatalog.systemAudio()) } else { outputs(.systemAudio).forEach { remove($0.key) } }
        }
        // Ranges are what a capture can plausibly use; a value outside fails here, not as an obscure error at record time.
        func int(_ key: String, _ range: ClosedRange<Int>) throws -> Int? { try Arg.int(o[key], key, range) }
        func each(_ kind: SourceKind, _ f: (inout SceneOutput) -> Void) {
            for i in outputs.indices where outputs[i].kind == kind { f(&outputs[i]) }
        }
        if let v = try int("screen_fps", 1...240) { each(.display) { $0.fps = Int32(v) } }
        if let v = o["screen_size"] as? String {
            switch v {
            case "native": each(.display) { $0.maxLongEdge = nil; $0.size = nil }
            case "auto": each(.display) { $0.maxLongEdge = 3840; $0.size = nil }
            default:
                let parts = v.split(separator: "x", omittingEmptySubsequences: false)
                guard parts.count == 2, let w = try? Arg.int(String(parts[0]), "width", Arg.pixels), let h = try? Arg.int(String(parts[1]), "height", Arg.pixels) else {
                    throw SnatchError.capture("screen_size: WxH (each \(Arg.pixels.lowerBound) to \(Arg.pixels.upperBound)), native or auto; got \"\(v)\"")
                }
                each(.display) { $0.size = [w, h] }
            }
        }
        if let v = try int("screen_long_edge", 0...Arg.pixels.upperBound) {
            guard v == 0 || v >= Arg.pixels.lowerBound else { throw SnatchError.capture("screen_long_edge: \(Arg.pixels.lowerBound) to \(Arg.pixels.upperBound), or 0 for native; got \(v)") }
            each(.display) { $0.size = nil; $0.maxLongEdge = v > 0 ? v : nil }
        }
        if let v = try int("screen_mbps", 1...2000) { each(.display) { $0.bitrate = v * 1_000_000 } }
        if let v = try int("camera_mbps", 1...2000) { each(.camera) { $0.bitrate = v * 1_000_000 } }
        if let v = try int("screen_bit_depth", 8...10) {
            guard v != 9 else { throw SnatchError.capture("screen_bit_depth: 8 or 10") }
            each(.display) { $0.tenBit = v == 10 }
        }
        for (key, kind) in [("screen_codec", SourceKind.display), ("camera_codec", .camera)] {
            guard let v = o[key] as? String else { continue }
            guard let c = VideoCodec(rawValue: v) else { throw SnatchError.capture("\(key): hevc, h264, proresProxy, proresLT") }
            each(kind) { $0.codec = c }
        }
        for (key, kind) in [("screen_name", SourceKind.display), ("camera_name", .camera), ("mic_name", .microphone)] {
            if let v = o[key] as? String, let first = outputs(kind).first { rename(first.key, to: v) }
        }
        if let map = o["audio_in_video"] as? [String: Any] {
            for (videoName, value) in map {
                guard let v = videos.first(where: { $0.name.caseInsensitiveCompare(videoName) == .orderedSame }) else {
                    throw SnatchError.notFound("no video output named \"\(videoName)\" (have: \(videos.map(\.name).joined(separator: ", ")))")
                }
                var keys: [String] = []
                for n in names(value) ?? [] where n != "none" && !n.isEmpty {
                    guard let a = audios.first(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) else {
                        throw SnatchError.notFound("no audio output named \"\(n)\" (have: \(audios.map(\.name).joined(separator: ", ")))")
                    }
                    keys.append(a.key)
                }
                for a in audios { setEmbedded(a.key, in: v.key, keys.contains(a.key)) }
            }
        }
    }

    // MARK: Resolving to devices

    /// How each stored source was found among the devices connected now.
    public struct Resolution: Codable, Sendable {
        public var role: String
        public var stored: String
        public var found: String?
        public var tier: MatchTier?
        public var ambiguous = false
    }

    public typealias Match = (source: SourceInfo, tier: MatchTier, ambiguous: Bool)

    /// Finds each output's device among those connected. Two outputs never claim the same device: exact matches
    /// are settled first, then the rest by model and name among what is left.
    public func resolve(catalog: [SourceInfo] = SourceCatalog.all()) -> [String: Match] {
        var out: [String: Match] = [:]
        var claimed = Set<String>()
        for exactPass in [true, false] {
            for o in outputs where out[o.key] == nil {
                if o.kind == .systemAudio { out[o.key] = (SourceCatalog.systemAudio(), .exact, false); continue }
                let pool = catalog.filter { $0.kind == o.kind && !claimed.contains($0.id) }
                guard let m = DeviceMatcher.match(o.source.fingerprint, in: pool), !exactPass || m.tier == .exact else { continue }
                out[o.key] = m
                claimed.insert(m.source.id)
            }
        }
        return out
    }

    /// Builds a TakeConfig for `folder` from the devices connected now. Throws if a source is missing.
    /// The take config for the devices connected now. Armed devices that are away (unplugged, lid closed) are skipped
    /// and stay in the scene, so they come back by themselves; `strict` fails instead (ad-hoc CLI takes).
    public func makeConfig(folder: URL, catalog: [SourceInfo] = SourceCatalog.all(), strict: Bool = false) throws -> (TakeConfig, [Resolution]) {
        var cfg = TakeConfig(folder: folder)
        var res: [Resolution] = []
        var missing: [String] = []
        let found = resolve(catalog: catalog)
        for o in outputs {
            guard let m = found[o.key] else {
                res.append(Resolution(role: o.name, stored: o.source.name))
                missing.append("\(o.name) \"\(o.source.name)\"")
                continue
            }
            res.append(Resolution(role: o.name, stored: o.source.name, found: m.source.name, tier: m.tier, ambiguous: m.ambiguous))
            if o.isVideo {
                var v = TakeConfig.Video(name: o.name, source: m.source)
                v.codec = o.codec; v.bitrate = o.bitrate
                v.fps = o.fps; v.maxLongEdge = o.maxLongEdge; v.tenBit = o.tenBit
                if let s = o.size, s.count == 2 { v.size = (s[0], s[1]) }
                v.audio = o.audio.filter { found[$0] != nil }.compactMap { self[$0]?.name }
                cfg.videos.append(v)
            } else {
                cfg.audios.append(TakeConfig.Audio(name: o.name, source: m.source))
            }
        }
        if strict, !missing.isEmpty { throw SnatchError.notFound("not connected: " + missing.joined(separator: ", ")) }
        if !outputs.isEmpty, cfg.videos.isEmpty, cfg.audios.isEmpty {
            throw SnatchError.notFound("none of the armed sources are connected: " + missing.joined(separator: ", "))
        }
        return (cfg, res)
    }
}
