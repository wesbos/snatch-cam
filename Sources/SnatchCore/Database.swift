import Foundation
import SQLite3

/// A minimal SQLite wrapper: one connection, serialized access, typed bindings.
public final class Database: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var depth = 0
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public enum Value: Sendable, Equatable {
        case int(Int64), double(Double), text(String), null
        public var int: Int? { if case .int(let v) = self { Int(v) } else { nil } }
        public var double: Double? {
            switch self { case .double(let v): v; case .int(let v): Double(v); default: nil }
        }
        public var text: String? { if case .text(let v) = self { v } else { nil } }
    }
    public typealias Row = [String: Value]

    public init(path: String) throws {
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw SnatchError.writer("open database \(path): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_busy_timeout(db, 3000)
        try exec("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;")
    }

    deinit { sqlite3_close_v2(db) }

    public func exec(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw SnatchError.writer("sql: \(msg)")
        }
    }

    @discardableResult
    public func run(_ sql: String, _ params: [Any?] = []) throws -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw SnatchError.writer("sql: \(String(cString: sqlite3_errmsg(db)))") }
        return sqlite3_last_insert_rowid(db)
    }

    public func query(_ sql: String, _ params: [Any?] = []) throws -> [Row] {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SnatchError.writer("sql: \(String(cString: sqlite3_errmsg(db)))") }
            var row: Row = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT: row[name] = .double(sqlite3_column_double(stmt, i))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(stmt, i)))
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    /// Runs `f` in one write transaction (all or nothing). Nested calls join the outer transaction.
    public func transaction<T>(_ f: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        if depth > 0 { return try f() }
        // IMMEDIATE: take the write lock now, so what `f` reads can't change under it (another process waits).
        try exec("BEGIN IMMEDIATE")
        depth += 1; defer { depth -= 1 }
        do { let r = try f(); try exec("COMMIT"); return r } catch { try? exec("ROLLBACK"); throw error }
    }

    /// Throws when the read fails: treating that as version 0 would re-run every migration.
    public func userVersion() throws -> Int {
        guard let v = try query("PRAGMA user_version").first?["user_version"]?.int else { throw SnatchError.writer("sql: can't read the schema version") }
        return v
    }

    private func prepare(_ sql: String, _ params: [Any?]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SnatchError.writer("sql prepare: \(String(cString: sqlite3_errmsg(db))) in \(sql)")
        }
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case nil: sqlite3_bind_null(stmt, idx)
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
            case let v as Double: sqlite3_bind_double(stmt, idx, v)
            case let v as Bool: sqlite3_bind_int64(stmt, idx, v ? 1 : 0)
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, Self.transient)
            case let v as Date: sqlite3_bind_double(stmt, idx, v.timeIntervalSince1970)
            default: sqlite3_bind_text(stmt, idx, String(describing: p!), -1, Self.transient)
            }
        }
        return stmt
    }
}
