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

    private static let updateLock = NSLock()

    /// Reads take.json, changes it and writes it back as one step, so two changes at once (a rating while an import
    /// lines up a clip) can't overwrite each other. Not for a take that is being recorded: the recorder keeps its own
    /// copy and writes that (see Library.isBeingRecorded).
    @discardableResult
    public static func update(_ folder: URL, _ change: (inout TakeManifest) throws -> Void) throws -> TakeManifest {
        try updateLock.withLock {
            var m = try load(folder)
            try change(&m)
            try m.save(to: folder)
            return m
        }
    }
}

/// Finishes takes that were interrupted (crash, kill -9, power loss). Their take.json still says "recording".
///
/// The movies are fragmented, so they already play up to the last fragment (≤ 2 s lost). Recovery rewrites each one
/// as a normal finished movie (a passthrough copy: no re-encoding, timecode kept) and fixes the WAV headers, which
/// are only patched once a second while recording.
///
/// A take only becomes "recovered" when every file that has media was finished. If one can't be (disk full, the
/// copy failed), the take stays "recording" with the reason in its problems, and the next launch tries again.
public enum Recovery {
    public struct Result: Codable, Sendable {
        public var folder: String
        public var durationSeconds: Double
        public var files: [String: Double] = [:]
        public var notes: [String] = []
    }

    /// Take folders under `root` (searched a few levels deep) whose manifest says "recording" and whose recorder is
    /// gone. `includingLive` also returns the ones that look like they are still being recorded (for --force).
    public static func findInterrupted(under root: URL, depth: Int = 4, includingLive: Bool = false) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        func walk(_ dir: URL, _ level: Int) {
            let manifest = dir.appendingPathComponent("take.json")
            if fm.fileExists(atPath: manifest.path) {
                if let m = try? TakeManifest.load(dir), m.status == "recording", includingLive || !isAlive(m.pid, since: m.startedAt) { found.append(dir) }
                return
            }
            guard level < depth, let kids = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return }
            for k in kids where (try? k.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { walk(k, level + 1) }
        }
        walk(root, 0)
        return found.sorted { $0.path < $1.path }
    }

    /// True if `pid` is the live recorder (this process included) of a take that started at `since`. A crashed
    /// recorder's pid gets reused, and after a power cut pids start low again, so existing is not enough: the
    /// process must be this user's, have been running when the take started, and be one of our programs.
    static func isAlive(_ pid: Int32?, since: Date? = nil) -> Bool {
        guard let pid, pid > 0 else { return false }
        // Signal 0 only asks. EPERM: the pid belongs to another user's process now (a system daemon), not a recorder.
        guard kill(pid, 0) == 0 else { return false }
        // Started after the take did: the pid was reused, even if it is this very process. (A few seconds of slack:
        // the take's start is frame zero by the wall clock.)
        if let since, let born = processStart(pid), born > since.addingTimeInterval(5) { return false }
        if pid == getpid() { return true }
        var buf = [CChar](repeating: 0, count: 1024)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return true }  // can't tell: be safe, leave it alone
        let name = String(cString: buf)
        return name == ProcessInfo.processInfo.processName || name == "snatch" || name == "SnatchCam"
    }

    static func processStart(_ pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
    }

    /// `force`: recover even though the take's process looks alive (only when you know nothing is recording it).
    public static func recover(_ folder: URL, force: Bool = false) async throws -> Result {
        try await recover(folder, force: force, finalize: finalizeMovie)
    }

    /// A file with no media in it: there is nothing to recover, now or later.
    struct NothingRecorded: Error {}
    /// Not this process's to recover: another one is recovering it or still recording it, or it was finished
    /// meanwhile. Not a failure.
    public struct Busy: Error, CustomStringConvertible { public var description: String }

    /// What a recovery pass did. `failed` holds takes whose files could not be finished ("TAKE: reason"); they stay
    /// interrupted and are tried again next time.
    public struct Summary: Encodable, Sendable {
        public var recovered: [Result] = []
        public var failed: [String] = []
    }

    /// Recovers each folder, keeping going past failures, and says which ones failed. Takes that are not ours to
    /// recover (`Busy`) are left out of both lists.
    public static func recover(_ folders: [URL], with recover: (URL) async throws -> Result = { try await Recovery.recover($0) },
                               after: (URL) -> Void = { _ in }) async -> Summary {
        var out = Summary()
        for t in folders {
            do { out.recovered.append(try await recover(t)) }
            catch is Busy {}
            catch { out.failed.append("\(t.lastPathComponent): \(Redact.describe(error))") }
            after(t)
        }
        return out
    }
    static let failedPrefix = "Recovery failed: "

    static func recover(_ folder: URL, force: Bool, finalize: (URL) async throws -> Double) async throws -> Result {
        let fm = FileManager.default
        // One process per take (the app, `snatch mcp` and `snatch recover` can all start at once after a crash).
        let claim = try Claim(folder)
        defer { claim.release() }
        // Read after claiming: another process may have just finished this take.
        let manifest = try TakeManifest.load(folder)
        guard manifest.status == "recording" else { throw Busy(description: "\(folder.lastPathComponent) is not interrupted (status \(manifest.status))") }
        guard force || !isAlive(manifest.pid, since: manifest.startedAt) else {
            throw Busy(description: "\(folder.lastPathComponent) is still being recorded by process \(manifest.pid!) (`snatch recover --force` if it is not)")
        }
        // The take is ours now, so temporary copies in it are from a recovery that died.
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(".recovering-") {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
        var result = Result(folder: folder.path, durationSeconds: 0)
        // Files an earlier attempt finished before it failed on another one: not copied again.
        let progressFile = folder.appendingPathComponent(".recovery.json")
        var done = (try? JSONDecoder().decode([String: Double].self, from: Data(contentsOf: progressFile))) ?? [:]
        var failed: [String] = []

        // A clip imported from a camera is already a finished file, with its own length and start.
        for f in manifest.files where f.external == nil {
            let url = folder.appendingPathComponent(f.name)
            guard fm.fileExists(atPath: url.path) else {
                result.notes.append("\(f.name): missing (the take stopped before it was written)")
                continue
            }
            if let seconds = done[f.name] { result.files[f.name] = seconds; continue }
            do {
                let seconds: Double
                switch url.pathExtension.lowercased() {
                case "mov", "mp4": seconds = try await finalize(url)
                case "wav":
                    // At most a header: the take stopped before any sound reached the file.
                    if (ExternalMedia.fileSize(url) ?? 0) <= 44 { throw NothingRecorded() }
                    seconds = try fixWav(url)
                default: continue
                }
                result.files[f.name] = seconds
                done[f.name] = seconds
                try? JSONEncoder().encode(done).write(to: progressFile, options: .atomic)
            } catch is NothingRecorded {
                result.notes.append("\(f.name): nothing was recorded in it (the take stopped too soon)")
            } catch {
                failed.append("\(f.name): \(error)")
            }
        }

        var report = manifest.report ?? TakeReport()
        report.problems.removeAll { $0.hasPrefix(failedPrefix) }
        guard failed.isEmpty else {
            // Not "recovered": that would be final, with the movies still unfinished. The reason goes on the take,
            // where the list shows it; the next launch or `snatch recover` tries again.
            report.problems.append(failedPrefix + failed.joined(separator: "; ") + ". It will be tried again at the next launch.")
            _ = try? TakeManifest.update(folder) { $0.report = report }
            throw SnatchError.writer("\(folder.lastPathComponent) is not recovered yet: \(failed.joined(separator: "; "))")
        }

        // The take ends where the shortest surviving file ends, so every file covers the whole take.
        result.durationSeconds = result.files.values.min() ?? 0
        report.problems.append(String(format: "Recovered after an interruption: %.1f s kept; up to the last 2 s before the interruption may be missing.", result.durationSeconds))
        report.problems += result.notes
        // Changed in one step: a rating given while the movies were being copied stays.
        try TakeManifest.update(folder) { $0.report = report; $0.status = "recovered"; $0.durationSeconds = result.durationSeconds }
        try? fm.removeItem(at: progressFile)
        claim.finish()
        return result
    }

    /// An exclusive lock on a file in the take folder: held while recovering, and dropped by the system if this
    /// process dies, so a claim never outlives its owner.
    struct Claim {
        let file: URL
        let fd: Int32

        init(_ folder: URL) throws {
            file = folder.appendingPathComponent(".recovery.lock")
            fd = open(file.path, O_CREAT | O_RDWR, 0o644)
            guard fd >= 0 else { throw SnatchError.writer("can't claim \(folder.lastPathComponent) for recovery: \(String(cString: strerror(errno)))") }
            // Only "someone else holds it" refuses. A volume that can't lock at all is recovered without one.
            if flock(fd, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
                close(fd)
                throw Busy(description: "\(folder.lastPathComponent) is being recovered by another process")
            }
        }

        /// Recovered: the lock file has no further use.
        func finish() { try? FileManager.default.removeItem(at: file) }
        func release() { flock(fd, LOCK_UN); close(fd) }
    }

    /// Whether a movie has its `moov` box. The first one is written with the first fragment, about two seconds in; a take
    /// that stopped before that has only sample data, which nothing describes. Throws when the file can't be read.
    static func hasIndex(_ url: URL) throws -> Bool {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let end = try h.seekToEnd()
        var at: UInt64 = 0
        while at + 8 <= end {
            try h.seek(toOffset: at)
            guard let head = try h.read(upToCount: 16).map([UInt8].init), head.count >= 8 else { return false }
            if head[4..<8].elementsEqual("moov".utf8) { return true }
            func number(_ bytes: ArraySlice<UInt8>) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
            var size = number(head[0..<4])
            if size == 1, head.count == 16 { size = number(head[8..<16]) }
            // 0: it goes on to the end of the file, as the sample data does until the first fragment is closed.
            guard size >= 8, size <= end - at else { return false }
            at += size
        }
        return false
    }

    /// Rewrites a fragmented movie as a finished one (passthrough). Returns its duration.
    static func finalizeMovie(_ url: URL) async throws -> Double {
        let fm = FileManager.default
        // No index: nothing will ever open it. Any other failure to open it may pass (a drive that is not there yet).
        guard try hasIndex(url) else { throw NothingRecorded() }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw NothingRecorded() }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw SnatchError.writer("cannot create passthrough export")
        }
        // The copy needs as much room again. Takes are often interrupted because the disk filled: say so up front.
        let dir = url.deletingLastPathComponent()
        if let size = ExternalMedia.fileSize(url), let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity, Int64(free) < size + (64 << 20) {
            throw SnatchError.writer("not enough free space to finish it (needs \(Scene.formatBytes(Double(size))), \(Scene.formatBytes(Double(free))) free)")
        }
        // A name of its own: nothing else can be writing to (or deleting) this copy.
        let tmp = dir.appendingPathComponent(".recovering-\(getpid())-\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        defer { try? fm.removeItem(at: tmp) }   // gone already when it replaced the original
        try await export.export(to: tmp, as: .mov)
        let out = try await AVURLAsset(url: tmp).load(.duration).seconds
        // Only replace the original if the copy really holds the media.
        guard out >= duration - 0.1 else {
            throw SnatchError.writer(String(format: "finalized copy too short (%.2f of %.2f s); original kept", out, duration))
        }
        _ = try fm.replaceItemAt(url, withItemAt: tmp)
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
