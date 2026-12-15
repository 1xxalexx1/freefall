import XCTest
@testable import MCP
import FreefallCore

final class MCPConfigWriterTests: XCTestCase {
    private var tempDirs: [URL] = []
    override func tearDown() {
        for d in tempDirs { try? FileManager.default.removeItem(at: d) }
        tempDirs = []
        super.tearDown()
    }

    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("freefall-mcp-test-\(UUID().uuidString)")
        tempDirs.append(d)
        return d
    }

    private func mode(of url: URL) throws -> mode_t {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        return st.st_mode
    }

    func testHTTPConfigContentAndMode() throws {
        let w = try MCPConfigWriter(sessionID: "abc-123", directory: tempDir())
        let url = try w.write(port: 4242, token: "tok", variant: .http)
        XCTAssertEqual(url.lastPathComponent, "freefall-mcp-abc-123.json")
        let m = try mode(of: url)
        XCTAssertEqual(m & 0o777, 0o600)
        XCTAssertEqual(m & S_IFMT, S_IFREG)
        let json = try JSONValue.parse(String(contentsOf: url, encoding: .utf8))
        let server = try XCTUnwrap(json["mcpServers"]?["freefall"])
        XCTAssertEqual(server["type"]?.stringValue, "http")
        XCTAssertEqual(server["url"]?.stringValue, "http://127.0.0.1:4242/mcp")
        XCTAssertEqual(server["headers"]?["Authorization"]?.stringValue, "Bearer tok")
    }

    func testStdioConfigContent() throws {
        let w = try MCPConfigWriter(sessionID: "s1", directory: tempDir())
        let url = try w.write(port: 9, token: "T", variant: .stdio(bridgePath: "/Applications/Freefall.app/Contents/MacOS/FreefallMCPBridge"))
        XCTAssertEqual(try mode(of: url) & 0o777, 0o600)
        let server = try XCTUnwrap(JSONValue.parse(String(contentsOf: url, encoding: .utf8))["mcpServers"]?["freefall"])
        XCTAssertEqual(server["command"]?.stringValue, "/Applications/Freefall.app/Contents/MacOS/FreefallMCPBridge")
        XCTAssertEqual(server["args"], ["--url", "http://127.0.0.1:9/mcp"])
        XCTAssertEqual(server["env"], ["FREEFALL_MCP_TOKEN": "T"])
    }

    func testDefaultLocationIsTmpAndRemoveDeletes() throws {
        let id = UUID().uuidString
        let w = try MCPConfigWriter(sessionID: id)
        XCTAssertEqual(w.fileURL.path, "/tmp/freefall-mcp-\(id).json")
        try w.write(port: 1, token: "t")
        XCTAssertTrue(FileManager.default.fileExists(atPath: w.fileURL.path))
        XCTAssertEqual(try mode(of: w.fileURL) & 0o777, 0o600)
        w.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.fileURL.path))
        w.remove() // idempotent
    }

    func testRewriteReplacesContentKeepsModeAndLeavesNoTempFiles() throws {
        let dir = tempDir()
        let w = try MCPConfigWriter(sessionID: "r", directory: dir)
        try w.write(port: 1, token: "first")
        try w.write(port: 2, token: "second")
        let text = try String(contentsOf: w.fileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("second") && !text.contains("first"))
        XCTAssertEqual(try mode(of: w.fileURL) & 0o777, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["freefall-mcp-r.json"])
    }

    func testMissingDirectoryIsCreatedWith0700() throws {
        let dir = tempDir().appendingPathComponent("nested")
        let w = try MCPConfigWriter(sessionID: "d", directory: dir)
        try w.write(port: 1, token: "t")
        XCTAssertEqual(try mode(of: dir) & 0o777, 0o700)
    }

    func testRewriteReplacesPlantedSymlinkInsteadOfFollowingIt() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let victim = dir.appendingPathComponent("victim.txt")
        try "untouched".write(to: victim, atomically: true, encoding: .utf8)
        let w = try MCPConfigWriter(sessionID: "link", directory: dir)
        try FileManager.default.createSymbolicLink(at: w.fileURL, withDestinationURL: victim)
        try w.write(port: 1, token: "secret")
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "untouched")
        XCTAssertEqual(try mode(of: w.fileURL) & S_IFMT, S_IFREG)
    }

    func testInvalidSessionIDsRejected() {
        for bad in ["", "../x", "a/b", "a b", "a.json", "é"] {
            XCTAssertThrowsError(try MCPConfigWriter(sessionID: bad), bad)
        }
    }

    func testConfigJSONStaysSingleDocumentWithSlashesUnescaped() throws {
        let s = try MCPConfigWriter.configJSON(port: 80, token: "t", variant: .http)
        XCTAssertTrue(s.contains("http://127.0.0.1:80/mcp"))
        XCTAssertFalse(s.contains("\n"))
    }
}
