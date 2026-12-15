import XCTest
@testable import MCP
import FreefallCore

final class StdioMCPServerTests: XCTestCase {
    func testEndToEndOverPipes() async throws {
        let ex = RecordingExecutor()
        let server = StdioMCPServer(executor: ex)
        let lines = [
            request(.int(1), "initialize", ["protocolVersion": "2025-03-26"]),
            notification("notifications/initialized"),
            request(.int(2), "tools/list"),
            toolsCall(.string("c"), "desktop_observe", ["mode": "ax"]),
            request(.int(4), "nope"),
            Data("garbage".utf8),
        ]
        let out = await runPiped(lines: lines) { i, o in await server.run(input: i, output: o) }
        // 5 replies: notification yields none.
        XCTAssertEqual(out.count, 5)
        let byID = Dictionary(grouping: try out.map { try decodeResponse($0) }, by: \.id)
        XCTAssertEqual(byID[.int(1)]?.first?.result?["serverInfo"]?["name"]?.stringValue, "freefall-desktop")
        XCTAssertEqual(byID[.int(2)]?.first?.result?["tools"]?.arrayValue?.count, 7)
        XCTAssertEqual(byID[.string("c")]?.first?.result?["content"]?.arrayValue?.count, 2)
        XCTAssertEqual(byID[.int(4)]?.first?.error?.code, -32601)
        XCTAssertEqual(byID[nil]?.first?.error?.code, -32700)
        XCTAssertEqual(ex.calls, [.observe(ObserveRequest(mode: .ax))])
    }

    func testSplitChunksAndUnterminatedFinalLine() async throws {
        let server = StdioMCPServer(executor: RecordingExecutor())
        let a = request(.int(1), "ping"), b = request(.int(2), "ping")
        var bytes = LineFramer.frame(a)
        bytes.append(b)                       // no trailing newline
        let stream = AsyncStream<Data> { c in
            for i in stride(from: 0, to: bytes.count, by: 5) { c.yield(bytes[i..<min(i + 5, bytes.count)]) }
            c.finish()
        }
        let outPipe = Pipe()
        await server.run(chunks: stream, output: outPipe.fileHandleForWriting)
        try outPipe.fileHandleForWriting.close()
        var framer = LineFramer()
        let lines = framer.push(outPipe.fileHandleForReading.readDataToEndOfFile())
        XCTAssertEqual(Set(try lines.map { try decodeResponse($0).id }), [.int(1), .int(2)])
    }

    func testSlowToolDoesNotBlockPing() async throws {
        let server = StdioMCPServer(executor: RecordingExecutor(delayNanos: 400_000_000))
        let inPipe = Pipe(), outPipe = Pipe()
        let task = Task { await server.run(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting) }
        try inPipe.fileHandleForWriting.write(contentsOf: LineFramer.frame(toolsCall(.int(1), "desktop_done", ["summary": "s"])))
        try inPipe.fileHandleForWriting.write(contentsOf: LineFramer.frame(request(.int(2), "ping")))
        try inPipe.fileHandleForWriting.close()
        await task.value
        try outPipe.fileHandleForWriting.close()
        var framer = LineFramer()
        let ids = try framer.push(outPipe.fileHandleForReading.readDataToEndOfFile()).map { try decodeResponse($0).id }
        XCTAssertEqual(ids, [.int(2), .int(1)])   // ping overtakes the slow call
    }

    func testEOFWithNoInputReturns() async {
        let out = await runPiped(lines: []) { i, o in await StdioMCPServer(executor: NullDesktopExecutor()).run(input: i, output: o) }
        XCTAssertTrue(out.isEmpty)
    }
}
