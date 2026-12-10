import AVFoundation
import Foundation

extension TakeManifest {
    static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Fractional seconds: whole-second dates are too coarse to line up a take with anything else.
        enc.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(isoFractional.string(from: date))
        }
        return enc
    }()

    static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            if let d = isoFractional.date(from: s) ?? isoWhole.date(from: s) { return d }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad date \(s)"))
        }
        return dec
    }()

    nonisolated(unsafe) static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    nonisolated(unsafe) static let isoWhole = ISO8601DateFormatter()

    public static func load(_ folder: URL) throws -> TakeManifest {
        try decoder.decode(TakeManifest.self, from: Data(contentsOf: folder.appendingPathComponent("take.json")))
    }

    /// Atomic write: a crash mid-write never leaves a half manifest.
    public func save(to folder: URL) throws {
        try Self.encoder.encode(self).write(to: folder.appendingPathComponent("take.json"), options: .atomic)
    }
}

/// Finishes takes that were interrupted (crash, kill -9, power loss). Their take.json still says "recording".
///
/// The movies are fragmented, so they already play up to the last fragment (≤ 2 s lost). Recovery rewrites each one
/// as a normal finished movie (a passthrough copy: no re-encoding, timecode kept) and fixes the WAV headers, which
/// are only patched once a second while recording.
public enum Recovery {
    public struct Result: Codable, Sendable {
        public var folder: String
        public var durationSeconds: Double
        public var files: [String: Double] = [:]
        public var notes: [String] = []
    }

    /// Take folders under `root` (searched a few levels deep) whose manifest says "recording".
    public static func findInterrupted(under root: URL, depth: Int = 4) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        func walk(_ dir: URL, _ level: Int) {
            let manifest = dir.appendingPathComponent("take.json")
            if fm.fileExists(atPath: manifest.path) {
                if let m = try? TakeManifest.load(dir), m.status == "recording", !isAlive(m.pid) { found.append(dir) }
                return
            }
            guard level < depth, let kids = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return }
            for k in kids where (try? k.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { walk(k, level + 1) }
        }
        walk(root, 0)
        return found.sorted { $0.path < $1.path }
    }

    /// True if `pid` is a live recorder process (this one included). A crashed recorder's pid may be reused by an
    /// unrelated program later, so the process must also be ours: same executable name as this one.
    static func isAlive(_ pid: Int32?) -> Bool {
        guard let pid, pid > 0 else { return false }
        if pid == getpid() { return true }
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        var buf = [CChar](repeating: 0, count: 1024)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return true }  // can't tell: be safe, leave it alone
        let name = String(cString: buf)
        return name == ProcessInfo.processInfo.processName || name == "snatch" || name == "SnatchCam"
    }

    public static func recover(_ folder: URL) async throws -> Result {
        var manifest = try TakeManifest.load(folder)
        guard manifest.status == "recording" else { throw SnatchError.capture("\(folder.lastPathComponent) is not interrupted (status \(manifest.status))") }
        guard !isAlive(manifest.pid) else { throw SnatchError.capture("\(folder.lastPathComponent) is still being recorded by process \(manifest.pid!)") }
        var result = Result(folder: folder.path, durationSeconds: 0)

        for f in manifest.files {
            let url = folder.appendingPathComponent(f.name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                result.notes.append("\(f.name): missing (the take stopped before it was written)")
                continue
            }
            do {
                let seconds: Double
                switch url.pathExtension.lowercased() {
                case "mov", "mp4": seconds = try await finalizeMovie(url)
                case "wav": seconds = try fixWav(url)
                default: continue
                }
                result.files[f.name] = seconds
            } catch {
                result.notes.append("\(f.name): could not recover (\(error))")
            }
        }

        // The take ends where the shortest surviving file ends, so every file covers the whole take.
        result.durationSeconds = result.files.values.min() ?? 0
        var report = manifest.report ?? TakeReport()
        report.problems.append(String(format: "Recovered after an interruption: %.1f s kept; up to the last 2 s before the interruption may be missing.", result.durationSeconds))
        report.problems += result.notes
        manifest.report = report
        manifest.status = "recovered"
        manifest.durationSeconds = result.durationSeconds
        try manifest.save(to: folder)
        return result
    }

    /// Rewrites a fragmented movie as a finished one (passthrough). Returns its duration.
    static func finalizeMovie(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration > 0 else { throw SnatchError.writer("no playable media") }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw SnatchError.writer("cannot create passthrough export")
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".recovering-\(url.lastPathComponent)")
        try? FileManager.default.removeItem(at: tmp)
        try await export.export(to: tmp, as: .mov)
        let out = try await AVURLAsset(url: tmp).load(.duration).seconds
        // Only replace the original if the copy really holds the media.
        guard out >= duration - 0.1 else {
            try? FileManager.default.removeItem(at: tmp)
            throw SnatchError.writer(String(format: "finalized copy too short (%.2f of %.2f s); original kept", out, duration))
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        return out
    }

    /// Sets the RIFF and data sizes from the real file length (whole frames only). Returns the duration.
    /// Never traps: this runs on every interrupted take at launch, whatever state its file is in.
    static func fixWav(_ url: URL) throws -> Double {
        let h = try FileHandle(forUpdating: url)
        defer { try? h.close() }
        let head = try h.read(upToCount: 4096) ?? Data()
        guard head.count > 44, head.prefix(4) == Data("RIFF".utf8) || head.prefix(4) == Data("RF64".utf8),
              let fmt = head.range(of: Data("fmt ".utf8)), let data = head.range(of: Data("data".utf8)),
              fmt.lowerBound + 24 <= head.count else {
            throw SnatchError.writer("not a WAV we wrote")
        }
        func u16(_ o: Int) -> Int { Int(head[o]) | Int(head[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        let sampleRate = u32(fmt.lowerBound + 12)
        let blockAlign = u16(fmt.lowerBound + 20)
        guard sampleRate > 0, blockAlign > 0 else { throw SnatchError.writer("corrupt WAV header") }
        let dataStart = UInt64(data.lowerBound + 8)
        let fileSize = try h.seekToEnd()
        guard fileSize >= dataStart else { throw SnatchError.writer("WAV shorter than its header") }
        let dataBytes = (fileSize - dataStart) / UInt64(blockAlign) * UInt64(blockAlign)
        try h.truncate(atOffset: dataStart + dataBytes)
        if dataBytes & 1 == 1 { try h.seekToEnd(); try h.write(contentsOf: Data(count: 1)) }
        // Files written since RF64 support have a reserved chunk right after "WAVE"; older ones do not.
        let tag = head.subdata(in: 12..<16)
        let hasReserve = (tag == Data("JUNK".utf8) || tag == Data("ds64".utf8)) && u32(16) == WavWriter.ds64Bytes
        try WavWriter.patchSizes(h, dataSizeOffset: dataStart - 4, dataBytes: dataBytes, blockAlign: blockAlign, hasReserve: hasReserve)
        try h.synchronize()
        return Double(dataBytes / UInt64(blockAlign)) / Double(sampleRate)
    }
}
