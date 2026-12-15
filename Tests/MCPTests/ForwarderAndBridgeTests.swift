import XCTest
@testable import MCP
import FreefallCore

final class ForwarderAndBridgeTests: XCTestCase {
    private var servers: [LocalMCPHTTPServer] = []
    override func tearDown() { servers.forEach { $0.stop() }; servers = []; super.tearDown() }

    private func startServer(_ ex: RecordingExecutor = RecordingExecutor()) async throws -> (url: URL, token: String, port: UInt16, server: LocalMCPHTTPServer) {
        let s = LocalMCPHTTPServer(executor: ex)
        servers.append(s)
        let (port, token) = try await s.start()
        return (URL(string: "http://127.0.0.1:\(port)/mcp")!, token, port, s)
    }

    // MARK: Forwarder

    func testSessionConfigurationEnablesKeepAliveReuse() {
        let c = MCPHTTPForwarder.makeConfiguration(timeout: 30)
        XCTAssertTrue(c.httpShouldUsePipelining)
        XCTAssertEqual(c.httpMaximumConnectionsPerHost, 4)
        XCTAssertEqual(c.connectionProxyDictionary?.isEmpty, true)
        XCTAssertNil(c.urlCache)
        XCTAssertFalse(c.httpShouldSetCookies)
        XCTAssertEqual(c.timeoutIntervalForRequest, 30)
        XCTAssertFalse(c.waitsForConnectivity)
    }

    func testConsecutiveCallsOnOneForwarderAllSucceed() async throws {
        let ex = RecordingExecutor()
        let (url, token, _, _) = try await startServer(ex)
        let f = MCPHTTPForwarder(url: url, token: token)
        for i in 0..<5 {
            let raw = await f.forward(line: toolsCall(.string("k\(i)"), "desktop_done", ["summary": .string("s\(i)")]))
            let reply = try XCTUnwrap(raw)
            XCTAssertEqual(try decodeResponse(reply).id, .string("k\(i)"))
        }
        XCTAssertEqual(ex.calls.count, 5)
    }

    func testForwardRequestReturnsServerResponseLine() async throws {
        let ex = RecordingExecutor()
        let (url, token, _, _) = try await startServer(ex)
        let f = MCPHTTPForwarder(url: url, token: token)
        let reply = await f.forward(line: toolsCall(.string("k"), "desktop_done", ["summary": "ok"]))
        let out = try XCTUnwrap(reply)
        XCTAssertFalse(out.contains(0x0A))
        let r = try decodeResponse(out)
        XCTAssertEqual(r.id, .string("k"))
        XCTAssertEqual(r.result?["content"]?.arrayValue?.first?["text"]?.stringValue, "done: ok")
        XCTAssertEqual(ex.calls, [.done(DoneRequest(summary: "ok"))])
    }

    func testForwardNotificationProducesNoOutput() async throws {
        let (url, token, _, _) = try await startServer()
        let f = MCPHTTPForwarder(url: url, token: token)
        let out = await f.forward(line: notification("notifications/initialized"))
        XCTAssertNil(out)
    }

    func testWrongTokenYieldsErrorResponseForRequestWithoutLeakingToken() async throws {
        let (url, token, _, _) = try await startServer()
        let secret = String(repeating: "f", count: 64)
        XCTAssertNotEqual(secret, token)
        let diag = DiagnosticsBox()
        let f = MCPHTTPForwarder(url: url, token: secret) { diag.add($0) }
        let r = try decodeResponse(await f.forward(line: request(.int(8), "ping")))
        XCTAssertEqual(r.id, .int(8))
        XCTAssertEqual(r.error?.code, JSONRPCError.serverErrorCode)
        XCTAssertTrue(r.error?.message.contains("401") == true)
        XCTAssertFalse(diag.all.isEmpty)
        for text in diag.all + [r.error?.message ?? ""] { XCTAssertFalse(text.contains(secret)); XCTAssertFalse(text.contains(token)) }
        let n = await f.forward(line: notification("notifications/initialized"))
        XCTAssertNil(n)
    }

    func testStoppedServerYieldsErrorResponse() async throws {
        let (url, token, port, server) = try await startServer()
        server.stop()
        for _ in 0..<40 where RawHTTP.canConnect(port: port) { try await Task.sleep(nanoseconds: 50_000_000) }
        let f = MCPHTTPForwarder(url: url, token: token)
        let r = try decodeResponse(await f.forward(line: request(.int(1), "ping")))
        XCTAssertEqual(r.id, .int(1))
        XCTAssertNotNil(r.error)
    }

    func testGarbageLineYieldsParseErrorWithoutNetwork() async throws {
        let f = MCPHTTPForwarder(url: URL(string: "http://127.0.0.1:1/mcp")!, token: "t")
        let r = try decodeResponse(await f.forward(line: Data("not json".utf8)))
        XCTAssertNil(r.id)
        XCTAssertEqual(r.error?.code, -32700)
    }

    func testForwarderRunLoopOverPipes() async throws {
        let (url, token, _, _) = try await startServer()
        let f = MCPHTTPForwarder(url: url, token: token)
        let out = await runPiped(lines: [
            request(.int(1), "initialize", ["protocolVersion": "2025-03-26"]),
            notification("notifications/initialized"),
            request(.int(2), "tools/list"),
        ]) { i, o in await f.run(input: i, output: o) }
        XCTAssertEqual(out.count, 2)
        let byID = Dictionary(uniqueKeysWithValues: try out.map { r -> (JSONRPCID?, JSONRPCResponse) in let x = try decodeResponse(r); return (x.id, x) })
        XCTAssertEqual(byID[.int(2)]?.result?["tools"]?.arrayValue?.count, 7)
        XCTAssertEqual(byID[.int(1)]?.result?["serverInfo"]?["name"]?.stringValue, "freefall-desktop")
    }

    // MARK: Bridge entry point

    func testBridgeStandaloneAnswersAndRejectsToolCalls() async throws {
        let out = await runPiped(lines: [
            request(.int(1), "initialize", ["protocolVersion": "2025-03-26"]),
            request(.int(2), "tools/list"),
            toolsCall(.int(3), "desktop_observe", ["mode": "ax"]),
        ]) { i, o in
            let code = await MCPBridge.run(arguments: ["--standalone"], input: i, output: o, errorOutput: FileHandle.nullDevice)
            XCTAssertEqual(code, 0)
        }
        XCTAssertEqual(out.count, 3)
        let byID = Dictionary(uniqueKeysWithValues: try out.map { r -> (JSONRPCID?, JSONRPCResponse) in let x = try decodeResponse(r); return (x.id, x) })
        XCTAssertEqual(byID[.int(2)]?.result?["tools"]?.arrayValue?.count, 7)
        XCTAssertEqual(byID[.int(3)]?.result?["isError"]?.boolValue, true)
        XCTAssertEqual(byID[.int(3)]?.result?["content"]?.arrayValue?.first?["text"]?.stringValue, "Freefall app is not running")
    }

    func testBridgeForwardModeEndToEnd() async throws {
        let (url, token, _, _) = try await startServer()
        let out = await runPiped(lines: [toolsCall(.int(1), "desktop_done", ["summary": "via bridge"])]) { i, o in
            let code = await MCPBridge.run(arguments: ["--url", url.absoluteString, "--token", token], input: i, output: o, errorOutput: FileHandle.nullDevice)
            XCTAssertEqual(code, 0)
        }
        XCTAssertEqual(try decodeResponse(out.first).result?["content"]?.arrayValue?.first?["text"]?.stringValue, "done: via bridge")
    }

    func testBridgeBadArgumentsExit2WithStderrOnly() async throws {
        let errPipe = Pipe(), outPipe = Pipe()
        let code = await MCPBridge.run(arguments: ["--bogus"], input: FileHandle.nullDevice, output: outPipe.fileHandleForWriting, errorOutput: errPipe.fileHandleForWriting)
        XCTAssertEqual(code, 2)
        try errPipe.fileHandleForWriting.close(); try outPipe.fileHandleForWriting.close()
        XCTAssertTrue(String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains("unknown argument"))
        XCTAssertTrue(outPipe.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }

    func testOptionsParsing() throws {
        XCTAssertEqual(try MCPBridgeOptions.parse(["--standalone"], environment: [:]).mode, .standalone)
        XCTAssertEqual(try MCPBridgeOptions.parse(["--standalone"], environment: ["FREEFALL_MCP_TOKEN": "env-tok"]).mode, .standalone)
        XCTAssertEqual(try MCPBridgeOptions.parse(["--url", "http://127.0.0.1:5/mcp", "--token", "t"], environment: [:]).mode,
                       .forward(url: URL(string: "http://127.0.0.1:5/mcp")!, token: "t"))
        XCTAssertEqual(try MCPBridgeOptions.parse(["--url", "http://127.0.0.1:5/mcp"], environment: ["FREEFALL_MCP_TOKEN": "env-tok"]).mode,
                       .forward(url: URL(string: "http://127.0.0.1:5/mcp")!, token: "env-tok"))
        XCTAssertEqual(try MCPBridgeOptions.parse(["--url", "http://127.0.0.1:5/mcp", "--token", "cli-tok"], environment: ["FREEFALL_MCP_TOKEN": "env-tok"]).mode,
                       .forward(url: URL(string: "http://127.0.0.1:5/mcp")!, token: "cli-tok"))
        let bad: [[String]] = [
            [], ["--url", "http://127.0.0.1:5/mcp"], ["--token", "t"], ["--url"],
            ["--url", "http://example.com/mcp", "--token", "t"],       // remote host: refuse to send the token
            ["--url", "https://127.0.0.1:5/mcp", "--token", "t"],
            ["--standalone", "--token", "t"], ["--url", "http://127.0.0.1:5/mcp", "--token", ""],
        ]
        for args in bad { XCTAssertThrowsError(try MCPBridgeOptions.parse(args, environment: [:]), "\(args)") }
        XCTAssertThrowsError(try MCPBridgeOptions.parse(["--url", "http://127.0.0.1:5/mcp"], environment: ["FREEFALL_MCP_TOKEN": ""]))
    }

    func testBridgeForwardModeWithEnvTokenEndToEnd() async throws {
        let (url, token, _, _) = try await startServer()
        let out = await runPiped(lines: [toolsCall(.int(1), "desktop_done", ["summary": "via env token"])]) { i, o in
            let code = await MCPBridge.run(
                arguments: ["--url", url.absoluteString],
                environment: ["FREEFALL_MCP_TOKEN": token],
                input: i,
                output: o,
                errorOutput: FileHandle.nullDevice
            )
            XCTAssertEqual(code, 0)
        }
        XCTAssertEqual(try decodeResponse(out.first).result?["content"]?.arrayValue?.first?["text"]?.stringValue, "done: via env token")
    }
}

final class DiagnosticsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
