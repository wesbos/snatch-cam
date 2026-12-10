import AVFoundation
import CryptoKit
import Foundation

/// Footage from cameras that record on their own (an Insta360 Luna on a card, an action cam): found on mounted
/// volumes, matched to takes by time, and copied in.
///
/// The card is only ever read: no renames, no sidecar files, no deletes. What has been imported is remembered in
/// the library database.
public enum ExternalMedia {
    public struct Card: Sendable, Equatable {
        public var volume: URL
        public var volumeName: String
        /// Stable per card (formatting changes it).
        public var volumeUUID: String
        /// "Insta360 Luna Ultra", or "Camera" when the card doesn't say.
        public var camera: String
        public var clips: [Clip]
    }

    public struct Clip: Sendable, Equatable, Codable, Identifiable {
        public var id: String { path }
        public var path: String
        public var name: String
        public var size: Int64
        /// When the clip started (the file's creation_time, UTC), and its length.
        public var start: Date?
        public var duration: Double?
        public var width: Int?
        public var height: Int?
        /// The low-resolution proxy the camera wrote next to it (Insta360 .lrv), if any.
        public var proxy: String?
    }

    /// A clip with where it belongs and whether it's been copied already.
    public struct Suggestion: Sendable, Identifiable {
        public var id: String { clip.id }
        public var clip: Clip
        /// The take it overlaps most (same project), if any.
        public var take: TakeRecord?
        /// Other takes it also runs through (a camera left rolling). It is filed with `take` only.
        public var alsoIn: [TakeRecord] = []
        /// The card it is on (Card.volumeUUID).
        public var volumeUUID: String?
        /// Seconds from the take's t0 to the clip's first frame (negative: the clip started first).
        public var offset: Double?
        public var imported: Bool
        /// Chosen in the review sheet; guessed from the picture at import when nil.
        public var shot: ExternalSync.ShotType?
    }

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    // MARK: Finding cards

    /// Mounted removable volumes with a camera folder (DCIM).
    public static func cards() -> [URL] {
        let keys: [URLResourceKey] = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey]
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return vols.filter { v in
            let r = try? v.resourceValues(forKeys: Set(keys))
            let removable = r?.volumeIsRemovable == true || r?.volumeIsEjectable == true || r?.volumeIsInternal == false
            var dir: ObjCBool = false
            return removable && FileManager.default.fileExists(atPath: v.appendingPathComponent("DCIM").path, isDirectory: &dir) && dir.boolValue
        }
    }

    /// Lists a card's clips (reading each file's header for start time and length).
    public static func scan(_ volume: URL) async -> Card {
        let fm = FileManager.default
        let uuid = (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString ?? volume.lastPathComponent
        let dcim = volume.appendingPathComponent("DCIM")
        var clips: [Clip] = []
        let files = (fm.enumerator(at: dcim, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])?.allObjects as? [URL]) ?? []
        let proxies = Set(files.filter { $0.pathExtension.lowercased() == "lrv" }.map(\.lastPathComponent))
        for f in files where videoExtensions.contains(f.pathExtension.lowercased()) {
            var c = Clip(path: f.path, name: f.lastPathComponent, size: Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0))
            let lrv = f.lastPathComponent.replacingOccurrences(of: "VID_", with: "LRV_").replacingOccurrences(of: ".\(f.pathExtension)", with: ".lrv")
            if proxies.contains(lrv) { c.proxy = f.deletingLastPathComponent().appendingPathComponent(lrv).path }
            let asset = AVURLAsset(url: f)
            c.duration = (try? await asset.load(.duration)).map(\.seconds)
            c.start = try? await asset.load(.creationDate)?.load(.dateValue)
            if c.start == nil { c.start = (try? f.resourceValues(forKeys: [.creationDateKey]))?.creationDate }
            if let track = try? await asset.loadTracks(withMediaType: .video).first, let size = try? await track.load(.naturalSize) {
                c.width = Int(size.width); c.height = Int(size.height)
            }
            clips.append(c)
        }
        clips.sort { ($0.start ?? .distantPast) < ($1.start ?? .distantPast) }
        return Card(volume: volume, volumeName: volume.lastPathComponent, volumeUUID: uuid, camera: cameraName(volume), clips: clips)
    }

    /// The camera model, from the card's own index when it has one (Insta360 writes it into DCIM/fileinfo_list.list).
    static func cameraName(_ volume: URL) -> String {
        if let d = try? Data(contentsOf: volume.appendingPathComponent("DCIM/fileinfo_list.list"), options: .mappedIfSafe) {
            let text = String(decoding: d.prefix(4096), as: UTF8.self)
            if let r = text.range(of: #"Insta360 [A-Za-z0-9 ]+"#, options: .regularExpression) {
                return text[r].trimmingCharacters(in: .whitespaces)
            }
        }
        return "Camera"
    }

    // MARK: Matching

    /// How far a camera's clock may be from this Mac's. The sound is searched this far either side of the clocks' guess.
    public static let clockTolerance: TimeInterval = 120

    /// Pairs each clip with the take it was recorded during, and marks imported ones.
    ///
    /// A clip belongs to a take when the two really overlap in time; being near one is not enough (b-roll shot a
    /// few minutes earlier is not an angle of the take). A camera's clock can be off, but then every clip on the
    /// card is off by the same amount: one shift within the tolerance is allowed for the whole card, and only when
    /// it makes more clips land in takes than the clocks as they are.
    public static func suggest(_ card: Card, takes: [TakeRecord], library: Library) -> [Suggestion] {
        let done = (try? library.importedClips(volume: card.volumeUUID)) ?? []
        let spans = takes.compactMap { t -> (take: TakeRecord, start: Date, end: Date)? in
            guard let ts = t.startedAt, let td = t.durationSeconds, td > 0 else { return nil }
            return (t, ts, ts.addingTimeInterval(td))
        }
        /// Takes the clip overlaps with its clock moved by `shift`, most overlap first.
        func matches(_ c: Clip, _ shift: Double) -> [(take: TakeRecord, start: Date, seconds: Double)] {
            guard let cs = c.start?.addingTimeInterval(shift), let dur = c.duration, dur > 0 else { return [] }
            let ce = cs.addingTimeInterval(dur)
            return spans.compactMap { t in
                let overlap = min(ce, t.end).timeIntervalSince(max(cs, t.start))
                return overlap >= min(1, dur / 2) ? (t.take, t.start, overlap) : nil
            }.sorted { $0.seconds > $1.seconds }
        }
        // Shifts worth trying: the ones that put a clip's start on a take's start, or its end on a take's end.
        var shifts: [Double] = [0]
        for c in card.clips {
            guard let cs = c.start, let dur = c.duration else { continue }
            for t in spans { shifts += [t.start.timeIntervalSince(cs), t.end.timeIntervalSince(cs.addingTimeInterval(dur))].filter { abs($0) <= clockTolerance } }
        }
        func matched(_ shift: Double) -> Int { card.clips.filter { !matches($0, shift).isEmpty }.count }
        // Most clips in takes wins; the clocks as they are win a tie, then the smallest correction.
        var shift = 0.0, most = matched(0)
        for candidate in shifts.dropFirst().sorted(by: { abs($0) < abs($1) }) {
            let count: Int = matched(candidate)
            if count > most { most = count; shift = candidate }
        }
        return card.clips.map { c in
            var s = Suggestion(clip: c, imported: done.contains(key(c)))
            s.volumeUUID = card.volumeUUID
            let found = matches(c, shift)
            if let best = found.first, let start = c.start {
                s.take = best.take
                s.offset = start.addingTimeInterval(shift).timeIntervalSince(best.start)
                s.alsoIn = found.dropFirst().map(\.take).sorted { $0.number < $1.number }
            }
            return s
        }
    }

    static func key(_ c: Clip) -> String { "\(c.name)|\(c.size)" }

    /// A take problem when a clip's clock drifts by more than a frame (at 30 fps) over the overlap, else nil.
    static func driftWarning(clip: String, drift: Double, overlap: Double) -> String? {
        let apart = abs(drift) * overlap
        guard apart > 1.0 / 30 else { return nil }
        return String(format: "%@: its clock drifts %+.0f ppm against the take's mic, so it is in sync at the start and %.0f ms %@ by the end", clip,
                      drift * 1e6, apart * 1000, drift > 0 ? "early" : "late")
    }

    // MARK: Copying

    /// Copies a clip (and its proxy) into the take's `external/<camera>/` folder, or the project's when it matches no
    /// take, and verifies the copy with SHA-256. The card is opened read-only.
    @discardableResult
    public static func importClip(_ s: Suggestion, card: Card, project: Project, library: Library,
                                  progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let shot: ExternalSync.ShotType
        if let chosen = s.shot { shot = chosen } else { shot = await ExternalSync.classify(s.clip, matchedTake: s.take != nil) }
        return try await importClip(s, shot: shot, card: card, project: project, library: library, progress: progress)
    }

    /// Copies into `…/external/<camera>/<shot>/`; for a take, then lines the clip up by sound.
    static func importClip(_ s: Suggestion, shot: ExternalSync.ShotType, card: Card, project: Project, library: Library,
                           progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let fm = FileManager.default
        let base = s.take.map { URL(fileURLWithPath: $0.folder) } ?? URL(fileURLWithPath: project.folder)
        let sub = "external/\(card.camera)/\(shot.rawValue)"
        let dir = base.appendingPathComponent(sub)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let placed = try place(URL(fileURLWithPath: s.clip.path), in: dir, name: s.clip.name, progress: progress)
        if let proxy = s.clip.proxy {
            _ = try? place(URL(fileURLWithPath: proxy), in: dir, name: URL(fileURLWithPath: proxy).lastPathComponent, progress: nil)
        }
        // Imported before under another shot type: the same bytes are here now, so the old copy would only be a
        // multi-gigabyte orphan. (Only when the checksums agree, and only inside this take or project.)
        var replaced: String?
        if let prior = try library.importRecord(volume: card.volumeUUID, key: key(s.clip)), prior.destination != placed.url.path,
           prior.sha256 == placed.sha256, prior.destination.hasPrefix(base.path + "/"), fileSize(URL(fileURLWithPath: prior.destination)) == s.clip.size,
           (try? fm.removeItem(atPath: prior.destination)) != nil {
            replaced = String(prior.destination.dropFirst(base.path.count + 1))
        }
        // Matched clips become another angle of the take.
        if let t = s.take {
            let folder = URL(fileURLWithPath: t.folder)
            let rel = "\(sub)/\(placed.url.lastPathComponent)"
            var f = TakeManifest.File(name: rel, kind: "video")
            f.external = card.camera
            f.shot = shot.rawValue
            // The cameras' clocks get within a second or two; the take's mic pins it to the sample.
            let files = try TakeManifest.load(folder).files
            let mic = files.first { $0.kind == "audio" && $0.source?.kind == .microphone }?.name ?? files.first { $0.kind == "audio" }?.name
            var driftNote: String?
            if let mic, let clock = s.offset {
                let micURL = folder.appendingPathComponent(mic)
                let r = await ExternalSync.align(clip: placed.url, takeAudio: micURL, clockOffset: clock, window: clockTolerance)
                f.offset = r.offset; f.syncMethod = r.method
                // The offset is exact where it was measured; over a long overlap the two clocks part.
                if r.method == "audio", let clipLength = s.clip.duration, let takeLength = try TakeManifest.load(folder).durationSeconds,
                   let d = await ExternalSync.drift(clip: placed.url, takeAudio: micURL, offset: r.offset, clipDuration: clipLength, takeDuration: takeLength) {
                    f.driftPPM = (d * 1e6).rounded()
                    driftNote = driftWarning(clip: rel, drift: d, overlap: min(clipLength, takeLength - r.offset) - max(0, -r.offset))
                }
            } else {
                f.offset = s.offset; f.syncMethod = "clock"
            }
            // Lining up takes seconds. The manifest is read again and changed in one step, so a rating given
            // meanwhile is not written over.
            try TakeManifest.update(folder) { m in
                // By full path: a clip with the same file name from another camera or shot folder is a different file.
                m.files.removeAll { $0.external != nil && ($0.name == rel || $0.name == replaced) }
                m.files.append(f)
                var report = m.report ?? TakeReport()
                report.problems.removeAll { $0.hasPrefix(rel + ": ") && $0.contains("drifts") }
                if let driftNote { report.problems.append(driftNote) }
                m.report = report
            }
            _ = try library.indexTake(folder: folder, project: project)
        }
        try library.recordImport(volume: card.volumeUUID, key: key(s.clip), destination: placed.url.path, sha256: placed.sha256)
        return placed.url
    }

    static func fileSize(_ url: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }

    /// Puts a verified copy of `src` in `dir` as `name` without ever replacing a different file. Cameras restart their
    /// numbering (C0001.MP4 after every format), so the name alone says nothing: a file already there with the same
    /// content is kept as it is (a re-import), anything else stays and the copy gets a free name ("C0001 2.MP4").
    static func place(_ src: URL, in dir: URL, name: String, progress: (@Sendable (Double) -> Void)?) throws -> (url: URL, sha256: String) {
        let fm = FileManager.default
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        let size = fileSize(src)
        var srcHash: String?
        for n in 1...999 {
            let candidate = dir.appendingPathComponent(n == 1 ? name : "\(stem) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            if fm.fileExists(atPath: candidate.path) {
                guard fileSize(candidate) == size else { continue }
                if srcHash == nil { srcHash = try sha256(src) }
                if try sha256(candidate) == srcHash { progress?(1); return (candidate, srcHash!) }
                continue
            }
            do { return (candidate, try copyVerified(src, to: candidate, progress: progress)) }
            catch let e as CocoaError where e.code == .fileWriteFileExists { continue }   // the name was taken meanwhile
        }
        throw SnatchError.writer("too many different files named \(name) in \(dir.path)")
    }

    /// Streams src → a temporary file next to dst while hashing, re-hashes the written file, then renames into place.
    /// `dst` must not exist: nothing is ever overwritten. Whatever goes wrong, the temporary file is removed.
    static func copyVerified(_ src: URL, to dst: URL, progress: (@Sendable (Double) -> Void)?) throws -> String {
        let fm = FileManager.default
        let dir = dst.deletingLastPathComponent()
        // Temporary files a killed import left behind (hours ago: not another import running now).
        for old in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where old.lastPathComponent.hasPrefix(".") && old.pathExtension == "importing" {
            if let d = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, d.timeIntervalSinceNow < -3600 { try? fm.removeItem(at: old) }
        }
        let input = try FileHandle(forReadingFrom: src)   // read-only: the card is never written
        defer { try? input.close() }
        let total = fileSize(src) ?? 1
        // Find out now, not after writing most of it.
        if let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init), free < total + (64 << 20) {
            throw SnatchError.writer("not enough space for \(src.lastPathComponent): it is \(Scene.formatBytes(Double(total))), \(Scene.formatBytes(Double(free))) free")
        }
        let tmp = dir.appendingPathComponent(".\(dst.lastPathComponent).\(UUID().uuidString.prefix(8)).importing")
        guard fm.createFile(atPath: tmp.path, contents: nil) else { throw SnatchError.writer("can't write \(tmp.path)") }
        defer { try? fm.removeItem(at: tmp) }   // gone already when the rename worked
        let output = try FileHandle(forWritingTo: tmp)
        defer { try? output.close() }
        var hasher = SHA256()
        var copied = 0.0
        while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            try output.write(contentsOf: chunk)
            copied += Double(chunk.count)
            progress?(min(1, copied / max(Double(total), 1)))
        }
        try output.synchronize()
        let want = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let got = try sha256(tmp)
        guard want == got else {
            throw SnatchError.writer("copy of \(src.lastPathComponent) didn't verify (checksum mismatch); the card is untouched")
        }
        try fm.moveItem(at: tmp, to: dst)   // fails if dst appeared meanwhile
        return want
    }

    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension Library {
    /// Keys ("name|size") of clips already copied from this card.
    public func importedClips(volume: String) throws -> Set<String> {
        let rows = try db.query("SELECT clip, destination FROM imports WHERE volume = ?", [volume])
        // A copy that was deleted since counts as not imported.
        return Set(rows.filter { FileManager.default.fileExists(atPath: $0["destination"]?.text ?? "") }.compactMap { $0["clip"]?.text })
    }

    /// Where a clip from this card was copied to last time, and the checksum of that copy.
    func importRecord(volume: String, key: String) throws -> (destination: String, sha256: String?)? {
        try db.query("SELECT destination, sha256 FROM imports WHERE volume = ? AND clip = ?", [volume, key]).first
            .flatMap { r in r["destination"]?.text.map { ($0, r["sha256"]?.text) } }
    }

    func recordImport(volume: String, key: String, destination: String, sha256: String) throws {
        try db.run("""
            INSERT INTO imports (volume, clip, destination, sha256, imported) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(volume, clip) DO UPDATE SET destination = excluded.destination, sha256 = excluded.sha256, imported = excluded.imported
            """, [volume, key, destination, sha256, Date()])
    }
}
