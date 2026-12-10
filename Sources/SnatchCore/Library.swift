import Foundation

public enum TakeRating: String, Codable, Sendable { case good, bad }

public struct Project: Codable, Sendable {
    public var id: Int
    public var name: String
    public var folder: String
    public var scene: Scene
    public var lastUsed: Date?
    public var takesFolder: URL { URL(fileURLWithPath: folder).appendingPathComponent("takes") }
}

public struct TakeRecord: Codable, Sendable {
    public var id: Int
    public var projectID: Int
    public var number: Int
    public var folder: String
    public var startedAt: Date?
    public var durationSeconds: Double?
    public var status: String
    public var rating: TakeRating?
    public var note: String?
    public var problems: Int
    /// Post-take processing (PipelineStatus): nil (not started), "queued", "transcribing", "summarizing", "done",
    /// "no speech", "interrupted", or "failed: …".
    public var pipeline: String?
    /// Why the last transcription run left the take without a title (the transcript itself is fine); nil if it didn't.
    public var titleError: String?
    public var files: [String]
}

/// Projects, scenes and takes. SQLite is the fast index; every take folder carries its own take.json, and
/// every project folder a project.json, so `rescan` can rebuild the index from disk at any time.
///
/// Layout: <root>/<Project>/takes/007 2026-12-08 14.22.10/{TALKING HEAD.mov, SCREEN.mov, MIC.wav, take.json}
public final class Library: @unchecked Sendable {
    public let db: Database
    public let root: URL

    /// `home` holds the database (default ~/Library/Application Support/Snatch Cam); `root` holds projects
    /// (default ~/Movies/Snatch Cam). SNATCH_HOME overrides both, for tests.
    public init(home: URL? = nil, root: URL? = nil) throws {
        let env = ProcessInfo.processInfo.environment["SNATCH_HOME"].map { URL(fileURLWithPath: $0) }
        let fm = FileManager.default
        let defaultHome = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Snatch Cam")
        let defaultRoot = fm.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("Snatch Cam")
        let home = home ?? env ?? defaultHome
        self.root = root ?? env?.appendingPathComponent("Projects") ?? defaultRoot
        let legacy = home == defaultHome && self.root == defaultRoot
        if legacy { Self.moveLegacyFolders(home: home, root: self.root) }
        db = try Database(path: home.appendingPathComponent("snatch.sqlite").path)
        try Self.migrate(db)
        // On every launch, not only the one that moved the folder: if that launch failed before getting here, the
        // stored paths would point at the old name for good.
        let oldRoot = self.root.deletingLastPathComponent().appendingPathComponent("Recorder")
        if legacy, !fm.fileExists(atPath: oldRoot.path), fm.fileExists(atPath: self.root.path) {
            try rewriteFolders(from: oldRoot.path, to: self.root.path)
        }
    }

    /// The app was called "Recorder" before 0.2: move its library and projects to the new names, once.
    static func moveLegacyFolders(home: URL, root: URL) {
        let fm = FileManager.default
        let oldHome = home.deletingLastPathComponent().appendingPathComponent("Recorder")
        let oldRoot = root.deletingLastPathComponent().appendingPathComponent("Recorder")
        if !fm.fileExists(atPath: home.path), fm.fileExists(atPath: oldHome.appendingPathComponent("recorder.sqlite").path) {
            try? fm.moveItem(at: oldHome, to: home)
            for ext in ["", "-wal", "-shm"] {
                try? fm.moveItem(at: home.appendingPathComponent("recorder.sqlite" + ext), to: home.appendingPathComponent("snatch.sqlite" + ext))
            }
        }
        // "Recorder" is a name anything could have used: only take the folder if it holds our projects.
        let ours = ((try? fm.contentsOfDirectory(at: oldRoot, includingPropertiesForKeys: nil)) ?? []).contains {
            fm.fileExists(atPath: $0.appendingPathComponent("project.json").path) || fm.fileExists(atPath: $0.appendingPathComponent("takes").path)
        }
        if ours, !fm.fileExists(atPath: root.path) { try? fm.moveItem(at: oldRoot, to: root) }
    }

    /// Points stored project and take folders under `from` at `to`. Safe to repeat. (substr, not LIKE: `_` and `%`
    /// in a path are ordinary characters. SQLite counts code points.)
    func rewriteFolders(from: String, to: String) throws {
        let n = from.unicodeScalars.count + 1
        try db.transaction {
            for table in ["projects", "takes"] {
                try db.run("UPDATE OR IGNORE \(table) SET folder = ? || substr(folder, ?) WHERE substr(folder, 1, ?) = ?", [to, n, n, from + "/"])
            }
        }
    }

    /// Schema steps, in order. Each runs once, in its own transaction together with its version bump.
    static let migrations: [(version: Int, apply: @Sendable (Database) throws -> Void)] = [
        (1, { db in
            try db.exec("""
            CREATE TABLE IF NOT EXISTS projects (
              id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE, folder TEXT NOT NULL UNIQUE,
              scene TEXT NOT NULL, created REAL NOT NULL, last_used REAL);
            CREATE TABLE IF NOT EXISTS takes (
              id INTEGER PRIMARY KEY, project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
              number INTEGER NOT NULL, folder TEXT NOT NULL UNIQUE, started REAL, duration REAL, status TEXT NOT NULL,
              rating TEXT, note TEXT, problems INTEGER NOT NULL DEFAULT 0, files TEXT NOT NULL DEFAULT '[]',
              UNIQUE(project_id, number));
            CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT);
            """)
        }),
        (2, { db in
            // Builds before migrations were transactional could die after the ALTER with the version still 1.
            if try !db.query("PRAGMA table_info(takes)").contains(where: { $0["name"]?.text == "pipeline" }) {
                try db.exec("ALTER TABLE takes ADD COLUMN pipeline TEXT")
            }
            try db.exec("""
            CREATE TABLE IF NOT EXISTS transcripts (
              take_id INTEGER PRIMARY KEY REFERENCES takes(id) ON DELETE CASCADE,
              provider TEXT, language TEXT, text TEXT NOT NULL, summary TEXT, updated REAL);
            CREATE VIRTUAL TABLE IF NOT EXISTS transcripts_fts USING fts5(text, summary, take_id UNINDEXED, tokenize = 'porter unicode61');
            """)
        }),
        (3, { db in
            // Clips copied from camera cards. IF NOT EXISTS: earlier builds made this table on first use, outside versioning.
            try db.exec("""
            CREATE TABLE IF NOT EXISTS imports (
              volume TEXT NOT NULL, clip TEXT NOT NULL, destination TEXT NOT NULL, sha256 TEXT, imported REAL,
              PRIMARY KEY (volume, clip));
            """)
        }),
        (4, { db in try db.exec("ALTER TABLE takes ADD COLUMN title_error TEXT") }),
    ]

    /// Brings the schema up to date. A step that fails (or a process that dies part-way) leaves the database exactly
    /// as it was; when the app and the CLI start together, the second waits and then sees the step is already done.
    static func migrate(_ db: Database, steps: [(version: Int, apply: @Sendable (Database) throws -> Void)] = migrations) throws {
        for step in steps where try db.userVersion() < step.version {
            try db.transaction {
                guard try db.userVersion() < step.version else { return }
                try step.apply(db)
                try db.exec("PRAGMA user_version = \(step.version)")
            }
        }
    }

    // MARK: Projects

    /// The name is also the folder name: nothing that escapes the projects folder ("..", "a/b") or hides in it (".x").
    /// Returned trimmed and in one Unicode form, so the same name typed two ways is the same name.
    public static func validProjectName(_ name: String) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !clean.isEmpty else { throw SnatchError.capture("a project needs a name") }
        guard !clean.hasPrefix("."), !clean.contains("/"), !clean.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw SnatchError.capture("invalid project name \"\(clean)\": it can't start with a dot or contain /")
        }
        return clean
    }

    /// Whether two names (or paths) are the same to a Mac's file system: case and Unicode form don't matter.
    static func same(_ a: String, _ b: String) -> Bool {
        a.precomposedStringWithCanonicalMapping.caseInsensitiveCompare(b.precomposedStringWithCanonicalMapping) == .orderedSame
    }

    public func createProject(name: String, folder: URL? = nil) throws -> Project {
        let clean = try Self.validProjectName(name)
        let dir = (folder ?? projectsFolder.appendingPathComponent(clean)).standardizedFileURL
        let all = try projects()
        if all.contains(where: { Self.same($0.name, clean) }) { throw SnatchError.capture("project \"\(clean)\" already exists") }
        if let other = all.first(where: { Self.same(URL(fileURLWithPath: $0.folder).standardizedFileURL.path, dir.path) }) {
            throw SnatchError.capture("\(dir.path) is already the folder of project \"\(other.name)\"")
        }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("takes"), withIntermediateDirectories: true)
        // A folder that already holds a project (its index was lost, or it came from another Mac) keeps its own scene
        // and gets its takes back. Otherwise a new project starts from the current one's scene, so devices carry over.
        let existing = Self.readProjectFile(dir)
        // That folder's project keeps its own name: rewriting its project.json under another one would rename a
        // project behind its back (and anything else using that folder would follow the wrong name).
        if let existing, !Self.same(existing.name, clean) {
            throw SnatchError.capture("\(dir.path) already holds project \"\(existing.name)\"; open it under that name")
        }
        let scene = existing?.scene ?? (try? currentProject())?.scene ?? Scene()
        // The row and "current" together: a failure between them would leave a project that was never switched to.
        let id = try db.transaction {
            let id = try db.run("INSERT INTO projects (name, folder, scene, created, last_used) VALUES (?, ?, ?, ?, ?)",
                                [clean, dir.path, try encode(scene), Date(), Date()])
            try setCurrent(Int(id))
            return id
        }
        let p = try project(id: Int(id))!
        try writeProjectFile(p)
        if existing != nil { _ = try? rescan(project: p) }
        return p
    }

    /// Adds a project folder that is already on disk (after a lost database, or copied from another Mac): its name and
    /// scene come from project.json, its takes from their take.json files.
    public func openProject(folder: URL) throws -> Project {
        let dir = folder.standardizedFileURL
        guard let file = Self.readProjectFile(dir) else { throw SnatchError.notFound("no readable project.json in \(dir.path)") }
        return try createProject(name: file.name, folder: dir)
    }

    public func projects() throws -> [Project] {
        try db.query("SELECT * FROM projects ORDER BY last_used DESC").map(projectFrom)
    }

    public func project(id: Int) throws -> Project? {
        try db.query("SELECT * FROM projects WHERE id = ?", [id]).first.map(projectFrom)
    }

    public func project(named name: String) throws -> Project? {
        try projects().first { Self.same($0.name, name) }
    }

    /// Exact name, then unique prefix, then unique substring (case-insensitive): fast switching from CLI/MCP.
    public func findProject(_ query: String) throws -> Project? {
        if let p = try project(named: query) { return p }
        let all = try projects()
        let q = query.lowercased()
        let prefix = all.filter { $0.name.lowercased().hasPrefix(q) }
        if prefix.count == 1 { return prefix[0] }
        let sub = all.filter { $0.name.lowercased().contains(q) }
        return sub.count == 1 ? sub[0] : nil
    }

    public func currentProject() throws -> Project? {
        guard let id = try db.query("SELECT value FROM settings WHERE key = 'current_project'").first?["value"]?.text.flatMap(Int.init) else { return nil }
        return try project(id: id)
    }

    public func setCurrent(_ id: Int) throws {
        try db.transaction {
            try db.run("INSERT INTO settings (key, value) VALUES ('current_project', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [String(id)])
            try db.run("UPDATE projects SET last_used = ? WHERE id = ?", [Date(), id])
        }
    }

    public func updateScene(_ scene: Scene, project id: Int) throws {
        try db.run("UPDATE projects SET scene = ? WHERE id = ?", [try encode(scene), id])
        if let p = try project(id: id) { try writeProjectFile(p) }
    }

    private struct ProjectFile: Codable { var name: String; var scene: Scene }

    private func writeProjectFile(_ p: Project) throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(ProjectFile(name: p.name, scene: p.scene)).write(to: URL(fileURLWithPath: p.folder).appendingPathComponent("project.json"), options: .atomic)
    }

    private static func readProjectFile(_ folder: URL) -> ProjectFile? {
        (try? Data(contentsOf: folder.appendingPathComponent("project.json"))).flatMap { try? JSONDecoder().decode(ProjectFile.self, from: $0) }
    }

    private func projectFrom(_ r: Database.Row) -> Project {
        let folder = r["folder"]!.text!
        // One scene this build can't read (written by a newer one, or damaged) must not hide every project: use the
        // copy in the folder's project.json, else an empty scene.
        let scene = (try? JSONDecoder().decode(Scene.self, from: Data(r["scene"]!.text!.utf8)))
            ?? Self.readProjectFile(URL(fileURLWithPath: folder))?.scene ?? Scene()
        return Project(id: r["id"]!.int!, name: r["name"]!.text!, folder: folder, scene: scene,
                       lastUsed: r["last_used"]?.double.map { Date(timeIntervalSince1970: $0) })
    }

    // MARK: Takes

    /// Reserves the next take number and names its folder ("007 2026-12-08 14.22.10"). The number is claimed on disk
    /// with a hidden marker created exclusively, so the app and `snatch record` starting together get different ones.
    public func newTakeFolder(in p: Project, at date: Date = Date()) throws -> (number: Int, folder: URL) {
        let fm = FileManager.default
        try fm.createDirectory(at: p.takesFolder, withIntermediateDirectories: true)
        // Highest number in the DB or on disk, so a take copied in by hand never gets overwritten. Only folders
        // count: "2026 notes.txt" in takes/ is not take 2026.
        let dbMax = try db.query("SELECT MAX(number) AS n FROM takes WHERE project_id = ?", [p.id]).first?["n"]?.int ?? 0
        let names = (try? fm.contentsOfDirectory(atPath: p.takesFolder.path)) ?? []
        let diskMax = names.filter { (try? p.takesFolder.appendingPathComponent($0).resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .compactMap(Self.takeNumber).max() ?? 0
        var n = max(dbMax, diskMax) + 1
        func marker(_ k: Int) -> URL { p.takesFolder.appendingPathComponent(".take-\(k)") }
        // Markers for numbers that have a take by now have done their job.
        for name in names where name.hasPrefix(".take-") { if let k = Int(name.dropFirst(6)), k < n { try? fm.removeItem(at: marker(k)) } }
        while true {
            let fd = open(marker(n).path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            if fd >= 0 {
                _ = "\(getpid())".withCString { write(fd, $0, strlen($0)) }
                close(fd)
                break
            }
            guard errno == EEXIST else { throw SnatchError.writer("can't reserve take \(n) in \(p.takesFolder.path): \(String(cString: strerror(errno)))") }
            // Claimed, but no folder yet. A start that failed (ours, or a process that is gone) leaves its marker:
            // reuse the number instead of skipping one each time. A live process is about to use it: take the next.
            // The marker is created empty and its pid written a moment later: an empty one that is still fresh is
            // another process between those two steps, not an abandoned claim.
            guard let owner = (try? String(contentsOf: marker(n), encoding: .utf8)).flatMap({ Int32($0) }), owner > 0 else {
                let made = (try? fm.attributesOfItem(atPath: marker(n).path))?[.modificationDate] as? Date
                if let made, Date().timeIntervalSince(made) < Self.markerGrace { n += 1; continue }
                break
            }
            if owner == getpid() || (kill(owner, 0) != 0 && errno == ESRCH) { break }
            n += 1
        }
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return (n, p.takesFolder.appendingPathComponent(String(format: "%03d ", n) + df.string(from: date)))
    }

    /// How long a take-number marker without a pid in it is taken to be one that is still being written.
    static let markerGrace: TimeInterval = 10

    static func takeNumber(_ folderName: String) -> Int? {
        Int(folderName.prefix { $0.isNumber })
    }

    /// Indexes (or re-indexes) one take folder from its take.json. Rating and note live in take.json too.
    @discardableResult
    public func indexTake(folder: URL, project p: Project) throws -> TakeRecord {
        var m = try TakeManifest.load(folder)
        // Rated while it was being recorded: the rating is only in the index (see `rate`), and the manifest its
        // recorder wrote doesn't have it. Keep it, and once the take is finished put it in take.json.
        if m.rating == nil, m.note == nil, let row = try take(folder: folder.path), row.status == "recording", row.rating != nil || row.note != nil {
            if m.status == "recording" { m.rating = row.rating; m.note = row.note }
            else { m = try TakeManifest.update(folder) { $0.rating = row.rating; $0.note = row.note } }
        }
        let number = Self.takeNumber(folder.lastPathComponent) ?? 0
        let files = (try? JSONEncoder().encode(m.files.map(\.name))).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        try db.run("""
            INSERT INTO takes (project_id, number, folder, started, duration, status, rating, note, problems, files)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(folder) DO UPDATE SET number = excluded.number, started = excluded.started, duration = excluded.duration,
              status = excluded.status, rating = excluded.rating, note = excluded.note, problems = excluded.problems, files = excluded.files
            """, [p.id, number, folder.path, m.startedAt, m.durationSeconds, m.status, m.rating?.rawValue, m.note,
                  m.report?.problems.count ?? 0, files])
        return try take(folder: folder.path)!
    }

    /// Indexes a take folder that is on disk but not in the index, in the project whose takes folder holds it.
    @discardableResult
    public func indexTake(at folder: String) throws -> TakeRecord {
        let url = URL(fileURLWithPath: folder)
        guard let p = try projects().first(where: { $0.takesFolder.path == url.deletingLastPathComponent().path }) else {
            throw SnatchError.notFound("no project has \(folder) in its takes folder")
        }
        return try indexTake(folder: url, project: p)
    }

    public func takes(project id: Int) throws -> [TakeRecord] {
        try db.query("SELECT * FROM takes WHERE project_id = ? ORDER BY number", [id]).map(takeFrom)
    }

    public func take(id: Int) throws -> TakeRecord? {
        try db.query("SELECT * FROM takes WHERE id = ?", [id]).first.map(takeFrom)
    }

    public func take(folder: String) throws -> TakeRecord? {
        try db.query("SELECT * FROM takes WHERE folder = ?", [folder]).first.map(takeFrom)
    }

    /// Take by number within a project ("7" → take 007).
    public func take(number: Int, project id: Int) throws -> TakeRecord? {
        try db.query("SELECT * FROM takes WHERE project_id = ? AND number = ?", [id, number]).first.map(takeFrom)
    }

    /// Whether a live recorder (this process or another) owns the take: it holds the manifest in memory and rewrites
    /// take.json at stop and on every marker, and its files are open.
    public func isBeingRecorded(_ folder: URL) -> Bool {
        guard let m = try? TakeManifest.load(folder) else { return false }
        return m.status == "recording" && Recovery.isAlive(m.pid, since: m.startedAt)
    }

    public func rate(take t: TakeRecord, _ rating: TakeRating?, note: String? = nil) throws -> TakeRecord {
        let folder = URL(fileURLWithPath: t.folder)
        if isBeingRecorded(folder) {
            // Written to take.json now, the recorder would write over it when it stops. It waits in the index, and
            // `indexTake` moves it into take.json when the finished take is indexed.
            let kept: String? = note.map { $0.isEmpty ? nil : $0 } ?? t.note
            try db.run("UPDATE takes SET rating = ?, note = ? WHERE id = ?", [rating?.rawValue, kept, t.id])
        } else {
            let m = try TakeManifest.update(folder) { m in
                m.rating = rating
                if let note { m.note = note.isEmpty ? nil : note }
            }
            try db.run("UPDATE takes SET rating = ?, note = ? WHERE id = ?", [rating?.rawValue, m.note, t.id])
        }
        return try take(id: t.id)!
    }

    /// Moves the take folder to the macOS Trash (never deletes) and drops it from the index.
    public func trash(take t: TakeRecord) throws -> URL? {
        // Its files are open and still growing: in the Trash it would be a broken take that can't be stopped properly.
        if isBeingRecorded(URL(fileURLWithPath: t.folder)) { throw SnatchError.capture("take \(t.number) is being recorded; stop it first") }
        // Deleted by hand (or the folder was moved away): there is nothing to move, only the row to drop. A folder
        // that is unreachable because its drive is gone is not this case: the take must stay listed.
        if !FileManager.default.fileExists(atPath: t.folder), FileManager.default.fileExists(atPath: URL(fileURLWithPath: t.folder).deletingLastPathComponent().path) {
            try deleteTakeRow(t.id)
            return nil
        }
        var trashed: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: t.folder), resultingItemURL: &trashed)
        try deleteTakeRow(t.id)
        return trashed as URL?
    }

    public struct RescanResult: Codable, Sendable {
        public var indexed = 0
        public var removed = 0
        /// Folders with a take.json that were left out of the index, each with the reason.
        public var skipped: [String] = []
    }

    /// Rebuilds the project's take index from the take.json files on disk (after moving, renaming or copying folders).
    public func rescan(project p: Project) throws -> RescanResult {
        let fm = FileManager.default
        // A drive that is unplugged must not look like an empty folder: that would drop every take and its transcript.
        let listed: [URL]
        do { listed = try fm.contentsOfDirectory(at: p.takesFolder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } catch {
            throw SnatchError.notFound("can't read \(p.takesFolder.path) (is its drive connected?); the take list was left as it is")
        }
        // Paths are built from the project's folder as stored, so they compare equal to the indexed ones (the listing
        // can spell the same folder differently, e.g. through /private).
        let dirs = listed.map { p.takesFolder.appendingPathComponent($0.lastPathComponent) }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("take.json").path) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var out = RescanResult()
        try db.transaction {
            let rows = try takes(project: p.id)
            let present = Set(dirs.map(\.path)), known = Set(rows.map(\.folder))
            var gone = rows.filter { !present.contains($0.folder) }
            // A renamed folder is still the same take (same start time): its row follows it, so the take keeps its
            // transcript and status.
            for d in dirs where !known.contains(d.path) {
                guard let started = (try? TakeManifest.load(d))?.startedAt,
                      let i = gone.firstIndex(where: { $0.startedAt.map { abs($0.timeIntervalSince(started)) < 0.001 } ?? false }) else { continue }
                try db.run("UPDATE takes SET folder = ? WHERE id = ?", [d.path, gone[i].id])
                gone.remove(at: i)
            }
            // Rows for folders that are gone leave before anything is added: one of them may hold a number a folder needs.
            for t in gone { try deleteTakeRow(t.id) }
            out.removed = gone.count
            for d in dirs {
                let number = Self.takeNumber(d.lastPathComponent) ?? 0
                // Two folders can't be the same take number (a copy, or two folders with no number in their names).
                if let other = try take(number: number, project: p.id), other.folder != d.path {
                    out.skipped.append("\(d.lastPathComponent): take \(number) is already \"\(URL(fileURLWithPath: other.folder).lastPathComponent)\"; start the folder name with a number of its own")
                    continue
                }
                let t: TakeRecord
                do { t = try indexTake(folder: d, project: p) } catch { out.skipped.append("\(d.lastPathComponent): \(error)"); continue }
                out.indexed += 1
                // Sidecars rebuild the search index too.
                if let tr = try? Transcript.load(d) {
                    let summary = try? String(contentsOf: d.appendingPathComponent("summary.md"), encoding: .utf8)
                    try? saveTranscript(tr, summary: summary, take: t.id)
                    // take.json doesn't carry the pipeline status; without one a rebuilt take looks untranscribed.
                    if t.pipeline == nil {
                        let silent = tr.words.isEmpty && tr.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        try? setPipeline(silent ? PipelineStatus.noSpeech : PipelineStatus.done, take: t.id)
                    }
                }
            }
        }
        return out
    }

    private func deleteTakeRow(_ id: Int) throws {
        try db.transaction {
            try db.run("DELETE FROM transcripts_fts WHERE take_id = ?", [id])
            try db.run("DELETE FROM takes WHERE id = ?", [id])
        }
    }

    // MARK: Transcripts and search

    /// Takes left queued/transcribing/summarizing by a process that quit: nothing is working on them now.
    @discardableResult
    public func markInterruptedPipelines() throws -> Int {
        let stuck = try db.query("SELECT id FROM takes WHERE pipeline IN ('queued', 'transcribing', 'summarizing', 'segmenting')").count
        try db.run("UPDATE takes SET pipeline = 'interrupted' WHERE pipeline IN ('queued', 'transcribing', 'summarizing', 'segmenting')")
        return stuck
    }

    /// The provider that made each take's transcript (take id → "xai", "apple", …).
    public func transcriptProviders(project id: Int) throws -> [Int: String] {
        var out: [Int: String] = [:]
        for r in try db.query("SELECT t.id AS id, x.provider AS provider FROM takes t JOIN transcripts x ON x.take_id = t.id WHERE t.project_id = ?", [id]) {
            if let i = r["id"]?.int, let p = r["provider"]?.text { out[i] = p }
        }
        return out
    }

    public func setPipeline(_ status: String?, take id: Int) throws {
        try db.run("UPDATE takes SET pipeline = ? WHERE id = ?", [status, id])
    }

    public func setTitleError(_ error: String?, take id: Int) throws {
        try db.run("UPDATE takes SET title_error = ? WHERE id = ?", [error, id])
    }

    public func saveTranscript(_ t: Transcript, summary: String?, take id: Int) throws {
        try db.transaction {
            try db.run("""
                INSERT INTO transcripts (take_id, provider, language, text, summary, updated) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(take_id) DO UPDATE SET provider = excluded.provider, language = excluded.language, text = excluded.text,
                  summary = excluded.summary, updated = excluded.updated
                """, [id, t.provider, t.language, t.text, summary, Date()])
            try db.run("DELETE FROM transcripts_fts WHERE take_id = ?", [id])
            try db.run("INSERT INTO transcripts_fts (text, summary, take_id) VALUES (?, ?, ?)", [t.text, summary ?? "", id])
        }
    }

    public struct SearchHit: Codable, Sendable {
        /// The take's id in the library (numbers repeat across projects).
        public var id: Int
        public var project: String
        public var take: Int
        public var folder: String
        public var rating: TakeRating?
        public var snippet: String
    }

    /// Turns what someone typed into an FTS5 query that can never be a syntax error: every word is matched as text
    /// (so don't, re-take, c++, 10:30 and AND are just words), "quoted phrases" stay phrases and word* stays a prefix.
    /// nil when there is nothing to search for (only punctuation).
    public static func ftsQuery(_ text: String) -> String? {
        var terms: [String] = []
        func add(_ t: Substring, prefix: Bool) {
            guard t.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            terms.append("\"" + t.replacingOccurrences(of: "\"", with: "\"\"") + "\"" + (prefix ? "*" : ""))
        }
        var rest = Substring(text)
        while let c = rest.first {
            if c.isWhitespace { rest.removeFirst(); continue }
            if c == "\"", let close = rest.dropFirst().firstIndex(of: "\"") {
                let phrase = rest[rest.index(after: rest.startIndex)..<close]
                rest = rest[rest.index(after: close)...]
                let prefix = rest.first == "*"
                if prefix { rest.removeFirst() }
                add(phrase, prefix: prefix)
                continue
            }
            // An unbalanced quote ends up here too, as part of a word.
            let word = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(word.count)
            let prefix = word.count > 1 && word.hasSuffix("*")
            add(prefix ? word.dropLast() : word, prefix: prefix)
        }
        return terms.isEmpty ? nil : terms.joined(separator: " ")
    }

    /// Full-text search over every take's transcript and summary: all the words, "exact phrases", prefix*.
    /// `raw` passes the text to SQLite as FTS5 syntax instead (OR, NOT, NEAR, column filters); a mistake there throws.
    public func search(_ query: String, project: Int? = nil, limit: Int = 50, raw: Bool = false) throws -> [SearchHit] {
        guard let match = raw ? query : Self.ftsQuery(query) else { return [] }
        let rows: [Database.Row]
        do {
            rows = try db.query("""
                SELECT t.id AS id, p.name AS project, t.number AS number, t.folder AS folder, t.rating AS rating,
                       snippet(transcripts_fts, 0, '«', '»', '…', 14) AS snip
                FROM transcripts_fts f JOIN takes t ON t.id = f.take_id JOIN projects p ON p.id = t.project_id
                WHERE transcripts_fts MATCH ? AND (? IS NULL OR t.project_id = ?)
                ORDER BY rank LIMIT ?
                """, [match, project, project, limit])
        } catch where raw {
            throw SnatchError.capture("search: \"\(query)\" is not valid FTS5 syntax (\(error))")
        }
        return rows.map { SearchHit(id: $0["id"]?.int ?? 0, project: $0["project"]?.text ?? "", take: $0["number"]?.int ?? 0, folder: $0["folder"]?.text ?? "",
                                    rating: $0["rating"]?.text.flatMap(TakeRating.init), snippet: $0["snip"]?.text ?? "") }
    }

    private func takeFrom(_ r: Database.Row) throws -> TakeRecord {
        TakeRecord(id: r["id"]!.int!, projectID: r["project_id"]!.int!, number: r["number"]!.int!, folder: r["folder"]!.text!,
                   startedAt: r["started"]?.double.map { Date(timeIntervalSince1970: $0) }, durationSeconds: r["duration"]?.double,
                   status: r["status"]!.text!, rating: r["rating"]?.text.flatMap(TakeRating.init), note: r["note"]?.text,
                   problems: r["problems"]?.int ?? 0, pipeline: r["pipeline"]?.text, titleError: r["title_error"]?.text,
                   files: (try? JSONDecoder().decode([String].self, from: Data((r["files"]?.text ?? "[]").utf8))) ?? [])
    }

    private func encode<T: Encodable>(_ v: T) throws -> String {
        String(decoding: try JSONEncoder().encode(v), as: UTF8.self)
    }
}
