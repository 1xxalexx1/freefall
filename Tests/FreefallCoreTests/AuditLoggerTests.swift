import XCTest
import SQLite3
@testable import FreefallCore

final class AuditLoggerTests: XCTestCase {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("freefall-audit-\(UUID().uuidString)", isDirectory: true)
    }

    private func sample(_ n: Int = 1) -> AuditEntry {
        AuditEntry(timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)), sessionID: "s1",
                   actionSummary: "click_element e\(n)", backendID: "direct-api", model: "claude-sonnet-4-5",
                   latencyMs: 420, inputTokens: 100, outputTokens: 20, cachedInputTokens: 5, costUSD: 0.0012)
    }

    func testWritesSQLiteAndJSONL() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = AuditLogger(directory: dir)
        try await logger.log(sample(1))
        try await logger.log(sample(2))

        let back = try await logger.entries()
        XCTAssertEqual(back, [sample(1), sample(2)])
        let limited = try await logger.entries(limit: 1)
        XCTAssertEqual(limited.count, 1)

        let lines = try String(contentsOf: logger.jsonlURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["timestamp", "session_id", "action_summary", "backend_id", "model",
                                        "latency_ms", "input_tokens", "output_tokens", "cached_input_tokens", "cost_usd"])
        XCTAssertEqual(obj["action_summary"] as? String, "click_element e1")
        XCTAssertTrue((obj["timestamp"] as? String)?.contains("T") == true)
    }

    func testSchemaHasNoBlobColumns() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = AuditLogger(directory: dir)
        try await logger.log(sample())

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(logger.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA table_info(audit_log)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        var cols: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            cols[String(cString: sqlite3_column_text(stmt, 1))] = String(cString: sqlite3_column_text(stmt, 2)).uppercased()
        }
        XCTAssertEqual(Set(cols.keys), ["id", "ts", "session_id", "action_summary", "backend_id", "model",
                                         "latency_ms", "input_tokens", "output_tokens", "cached_input_tokens", "cost_usd"])
        XCTAssertTrue(cols.values.allSatisfy { ["INTEGER", "REAL", "TEXT"].contains($0) }, "\(cols)")
        for name in cols.keys {
            for banned in ["image", "audio", "blob", "frame", "screenshot", "pcm"] {
                XCTAssertFalse(name.contains(banned), name)
            }
        }
    }

    func testDisabledWritesNothing() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = AuditLogger(directory: dir, enabled: false)
        try await logger.log(sample())
        let enabledNow = await logger.isEnabled
        XCTAssertFalse(enabledNow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        let none = try await logger.entries()
        XCTAssertEqual(none, [])

        await logger.setEnabled(true)
        try await logger.log(sample())
        let one = try await logger.entries()
        XCTAssertEqual(one.count, 1)
        await logger.setEnabled(false)
        try await logger.log(sample(2))
        let still = try await logger.entries()
        XCTAssertEqual(still.count, 1)
    }

    func testPersistsAcrossInstances() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await AuditLogger(directory: dir).log(sample(1))
        let second = AuditLogger(directory: dir)
        try await second.log(sample(2))
        let all = try await second.entries()
        XCTAssertEqual(all.count, 2)
    }
}
