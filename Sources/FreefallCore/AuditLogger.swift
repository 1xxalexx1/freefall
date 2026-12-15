import Foundation
import SQLite3

/// Text-only audit record. Never contains images or audio.
public struct AuditEntry: Sendable, Equatable, Codable {
    public var timestamp: Date
    public var sessionID: String
    public var actionSummary: String
    public var backendID: String
    public var model: String
    public var latencyMs: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int
    public var costUSD: Double

    public init(timestamp: Date = Date(), sessionID: String, actionSummary: String, backendID: String,
                model: String, latencyMs: Int, inputTokens: Int = 0, outputTokens: Int = 0,
                cachedInputTokens: Int = 0, costUSD: Double = 0) {
        self.timestamp = timestamp; self.sessionID = sessionID; self.actionSummary = actionSummary
        self.backendID = backendID; self.model = model; self.latencyMs = latencyMs
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens; self.costUSD = costUSD
    }

    enum CodingKeys: String, CodingKey {
        case timestamp
        case sessionID = "session_id", actionSummary = "action_summary", backendID = "backend_id"
        case model
        case latencyMs = "latency_ms", inputTokens = "input_tokens", outputTokens = "output_tokens"
        case cachedInputTokens = "cached_input_tokens", costUSD = "cost_usd"
    }
}

public enum AuditError: Error, Sendable, Equatable {
    case sqlite(String)
}

/// Owns the sqlite handle so it is closed when the logger goes away (actor deinit can't touch it on macOS 15.0).
private final class DBHandle: @unchecked Sendable {
    let ptr: OpaquePointer
    init(_ ptr: OpaquePointer) { self.ptr = ptr }
    deinit { sqlite3_close(ptr) }
}

public actor AuditLogger {
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Freefall", isDirectory: true)
            .appendingPathComponent("audit", isDirectory: true)
    }

    public nonisolated let directory: URL
    public nonisolated var jsonlURL: URL { directory.appendingPathComponent("audit.jsonl") }
    public nonisolated var databaseURL: URL { directory.appendingPathComponent("audit.sqlite") }

    private var enabled: Bool
    private var handle: DBHandle?

    public init(directory: URL = AuditLogger.defaultDirectory, enabled: Bool = true) {
        self.directory = directory
        self.enabled = enabled
    }

    public var isEnabled: Bool { enabled }
    public func setEnabled(_ value: Bool) { enabled = value }

    /// No-op when disabled.
    public func log(_ entry: AuditEntry) throws {
        guard enabled else { return }
        let db = try openDatabase()
        try insert(entry, into: db)
        try appendJSONL(entry)
    }

    /// Reads back from SQLite in insertion order. Empty if nothing was ever logged.
    public func entries(limit: Int? = nil) throws -> [AuditEntry] {
        guard handle != nil || FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
        let db = try openDatabase()
        var sql = """
        SELECT ts, session_id, action_summary, backend_id, model, latency_ms,
               input_tokens, output_tokens, cached_input_tokens, cost_usd
        FROM audit_log ORDER BY id ASC
        """
        if let limit { sql += " LIMIT \(max(0, limit))" }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(stmt) }
        var out: [AuditEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
            out.append(AuditEntry(
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                sessionID: text(1), actionSummary: text(2), backendID: text(3), model: text(4),
                latencyMs: Int(sqlite3_column_int64(stmt, 5)),
                inputTokens: Int(sqlite3_column_int64(stmt, 6)),
                outputTokens: Int(sqlite3_column_int64(stmt, 7)),
                cachedInputTokens: Int(sqlite3_column_int64(stmt, 8)),
                costUSD: sqlite3_column_double(stmt, 9)))
        }
        return out
    }

    // MARK: Private

    private func openDatabase() throws -> OpaquePointer {
        if let handle { return handle.ptr }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var raw: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &raw) == SQLITE_OK, let opened = raw else {
            let msg = raw.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let raw { sqlite3_close(raw) }
            throw AuditError.sqlite(msg)
        }
        let schema = """
        CREATE TABLE IF NOT EXISTS audit_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts REAL NOT NULL,
            session_id TEXT NOT NULL,
            action_summary TEXT NOT NULL,
            backend_id TEXT NOT NULL,
            model TEXT NOT NULL,
            latency_ms INTEGER NOT NULL,
            input_tokens INTEGER NOT NULL,
            output_tokens INTEGER NOT NULL,
            cached_input_tokens INTEGER NOT NULL,
            cost_usd REAL NOT NULL
        )
        """
        guard sqlite3_exec(opened, schema, nil, nil, nil) == SQLITE_OK else {
            let err = lastError(opened)
            sqlite3_close(opened)
            throw err
        }
        handle = DBHandle(opened)
        return opened
    }

    private func insert(_ e: AuditEntry, into db: OpaquePointer) throws {
        let sql = """
        INSERT INTO audit_log (ts, session_id, action_summary, backend_id, model, latency_ms,
            input_tokens, output_tokens, cached_input_tokens, cost_usd)
        VALUES (?,?,?,?,?,?,?,?,?,?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_double(stmt, 1, e.timestamp.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 2, e.sessionID, -1, transient)
        sqlite3_bind_text(stmt, 3, e.actionSummary, -1, transient)
        sqlite3_bind_text(stmt, 4, e.backendID, -1, transient)
        sqlite3_bind_text(stmt, 5, e.model, -1, transient)
        sqlite3_bind_int64(stmt, 6, Int64(e.latencyMs))
        sqlite3_bind_int64(stmt, 7, Int64(e.inputTokens))
        sqlite3_bind_int64(stmt, 8, Int64(e.outputTokens))
        sqlite3_bind_int64(stmt, 9, Int64(e.cachedInputTokens))
        sqlite3_bind_double(stmt, 10, e.costUSD)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError(db) }
    }

    private func appendJSONL(_ entry: AuditEntry) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)
                .timeZone(separator: .omitted)))
        }
        var line = try enc.encode(entry)
        line.append(0x0A)
        let url = jsonlURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try line.write(to: url)
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    private func lastError(_ db: OpaquePointer) -> AuditError {
        .sqlite(String(cString: sqlite3_errmsg(db)))
    }
}
