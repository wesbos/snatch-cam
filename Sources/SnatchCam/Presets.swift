import Foundation
import SnatchCore

/// Named encoding settings for a display or camera output: a few built in, plus the user's own (saved in defaults).
struct EncodingPreset: Codable, Hashable, Identifiable {
    var id: String { "\(kind.rawValue):\(name)" }
    var name: String
    var kind: SourceKind
    var codec: VideoCodec
    var bitrate: Int
    /// Displays only.
    var fps: Int32?
    var maxLongEdge: Int?
    var tenBit: Bool?
    var note: String?

    static let builtIn: [EncodingPreset] = [
        .init(name: "Screen tutorial", kind: .display, codec: .hevc, bitrate: 60_000_000, fps: 30, maxLongEdge: 3840, tenBit: true,
              note: "Crisp text, sane files (≈27 GB/h)"),
        .init(name: "Smooth motion (60 fps)", kind: .display, codec: .hevc, bitrate: 80_000_000, fps: 60, maxLongEdge: 3840, tenBit: true,
              note: "Scrolling, games, animation"),
        .init(name: "Small files", kind: .display, codec: .hevc, bitrate: 20_000_000, fps: 30, maxLongEdge: 2560, tenBit: false,
              note: "Long recordings, quick shares (≈9 GB/h)"),
        .init(name: "Max quality (native)", kind: .display, codec: .hevc, bitrate: 120_000_000, fps: 30, maxLongEdge: nil, tenBit: true,
              note: "Full resolution; heavy on the encoder"),
        .init(name: "Edit-ready (ProRes Proxy)", kind: .display, codec: .proresProxy, bitrate: 60_000_000, fps: 30, maxLongEdge: 2560, tenBit: true,
              note: "Smooth editing, big files; separate encoder"),
        .init(name: "Standard", kind: .camera, codec: .hevc, bitrate: 45_000_000, note: "Good 4K talking head (≈20 GB/h)"),
        .init(name: "High quality", kind: .camera, codec: .hevc, bitrate: 80_000_000, note: "Grading headroom"),
        .init(name: "Small files", kind: .camera, codec: .hevc, bitrate: 20_000_000, note: "Long recordings (≈9 GB/h)"),
        .init(name: "Compatible (H.264)", kind: .camera, codec: .h264, bitrate: 50_000_000, note: "Plays anywhere"),
        .init(name: "Edit-ready (ProRes LT)", kind: .camera, codec: .proresLT, bitrate: 45_000_000, note: "Smooth editing, big files"),
    ]

    static var saved: [EncodingPreset] {
        get { (UserDefaults.standard.data(forKey: "encodingPresets")).flatMap { try? JSONDecoder().decode([EncodingPreset].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "encodingPresets") }
    }

    static func all(_ kind: SourceKind) -> (builtIn: [EncodingPreset], saved: [EncodingPreset]) {
        (builtIn.filter { $0.kind == kind }, saved.filter { $0.kind == kind })
    }

    init(name: String, kind: SourceKind, codec: VideoCodec, bitrate: Int, fps: Int32? = nil, maxLongEdge: Int? = nil, tenBit: Bool? = nil, note: String? = nil) {
        self.name = name; self.kind = kind; self.codec = codec; self.bitrate = bitrate
        self.fps = fps; self.maxLongEdge = maxLongEdge; self.tenBit = tenBit; self.note = note
    }

    /// The output's current settings as a preset.
    init(name: String, from o: SceneOutput) {
        self.init(name: name, kind: o.kind, codec: o.codec, bitrate: o.bitrate,
                  fps: o.kind == .display ? o.fps : nil, maxLongEdge: o.kind == .display ? o.maxLongEdge : nil,
                  tenBit: o.kind == .display ? o.tenBit : nil)
    }

    func apply(to o: inout SceneOutput) {
        o.codec = codec
        o.bitrate = bitrate
        if kind == .display {
            if let fps { o.fps = fps }
            o.size = nil
            o.maxLongEdge = maxLongEdge
            if let tenBit { o.tenBit = tenBit }
        }
    }

    func matches(_ o: SceneOutput) -> Bool {
        guard o.kind == kind, o.codec == codec else { return false }
        if !o.isProRes && o.bitrate != bitrate { return false }
        if kind == .display { return o.fps == fps && o.maxLongEdge == maxLongEdge && o.size == nil && o.tenBit == tenBit }
        return true
    }
}
