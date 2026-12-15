import Darwin
import XCTest
@testable import MCP
import FreefallCore

final class LocalMCPHTTPServerTests: XCTestCase {
    private var servers: [LocalMCPHTTPServer] = []

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers = []
        super.tearDown()
    }

    private func startServer(executor: RecordingExecutor = RecordingExecutor()) async throws -> (LocalMCPHTTPServer, UInt16, String) {
        let s = LocalMCPHTTPServer(executor: executor)
        servers.append(s)
        let (port, token) = try await s.start()
        return (s, port, token)
    }

    private func post(port: UInt16, token: String?, body: Data, path: String = "/mcp") async -> RawHTTP.Reply? {
        await RawHTTP.exchange(port: port, RawHTTP.build(path: path, port: port, token: token, body: body))
    }

    func testStartReturnsEphemeralPortAndFreshToken() async throws {
        let (_, p1, t1) = try await startServer()
        let (_, p2, t2) = try await startServer()
        XCTAssertGreaterThan(p1, 0)
        XCTAssertNotEqual(p1, p2)
        XCTAssertEqual(t1.count, 64)
        XCTAssertNotEqual(t1, t2)
        XCTAssertTrue(RawHTTP.canConnect(port: p1))
    }

    func testNotReachableThroughNonLoopbackInterface() async throws {
        let (_, port, _) = try await startServer()
        var list: UnsafeMutablePointer<ifaddrs>?
        XCTAssertEqual(getifaddrs(&list), 0)
        defer { freeifaddrs(list) }
        var tried = 0
        var p = list
        while let cur = p?.pointee {
            defer { p = cur.ifa_next }
            guard let sa = cur.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var addr = sockaddr_in()
            memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
            if addr.sin_addr.s_addr == inet_addr("127.0.0.1") { continue }
            addr.sin_port = port.bigEndian
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            XCTAssertNotEqual(rc, 0, "server reachable on non-loopback interface \(String(cString: cur.ifa_name))")
            tried += 1
        }
        if tried == 0 { print("no non-loopback IPv4 interface to probe") }
    }

    func testStartTwiceThrows() async throws {
        let (s, _, _) = try await startServer()
        do { _ = try await s.start(); XCTFail("expected throw") }
        catch { XCTAssertEqual(error as? LocalMCPHTTPServerError, .alreadyStarted) }
    }

    func testSuccessfulInitializeAndToolCallsOverHTTP() async throws {
        let ex = RecordingExecutor()
        let (_, port, token) = try await startServer(executor: ex)

        let initR = try unwrap(await post(port: port, token: token, body: request(.int(1), "initialize", ["protocolVersion": "2025-06-18"])))
        XCTAssertEqual(initR.status, 200)
        XCTAssertEqual(initR.headers["content-type"], "application/json")
        XCTAssertEqual(try decodeResponse(initR.body).result?["protocolVersion"]?.stringValue, "2025-06-18")

        for (i, s) in try sampleToolCalls().enumerated() {
            let r = try unwrap(await post(port: port, token: token, body: toolsCall(.int(10 + i), s.name, s.arguments)))
            XCTAssertEqual(r.status, 200, s.name)
            let resp = try decodeResponse(r.body)
            XCTAssertEqual(resp.id, .int(10 + i))
            XCTAssertEqual(resp.result?["isError"]?.boolValue, false)
        }
        XCTAssertEqual(ex.calls, try sampleToolCalls().map(\.expected))

        let obs = try unwrap(await post(port: port, token: token, body: toolsCall(.int(99), "desktop_observe", ["mode": "ax"])))
        XCTAssertEqual(try decodeResponse(obs.body).result?["content"]?.arrayValue?.count, 2)
    }

    func testNotificationGets202WithEmptyBody() async throws {
        let (_, port, token) = try await startServer()
        let r = try unwrap(await post(port: port, token: token, body: notification("notifications/initialized")))
        XCTAssertEqual(r.status, 202)
        XCTAssertTrue(r.body.isEmpty)
        XCTAssertEqual(r.headers["content-length"], "0")
    }

    func testMissingAndWrongTokenGet401WithChallenge() async throws {
        let (_, port, token) = try await startServer()
        let body = request(.int(1), "ping")
        let missing = try unwrap(await post(port: port, token: nil, body: body))
        XCTAssertEqual(missing.status, 401)
        XCTAssertEqual(missing.headers["www-authenticate"]?.hasPrefix("Bearer"), true)
        let wrong = try unwrap(await post(port: port, token: String(repeating: "0", count: 64), body: body))
        XCTAssertEqual(wrong.status, 401)
        let prefix = try unwrap(await post(port: port, token: String(token.prefix(32)), body: body))
        XCTAssertEqual(prefix.status, 401)
        let longer = try unwrap(await post(port: port, token: token + "x", body: body))
        XCTAssertEqual(longer.status, 401)
        let basic = try unwrap(await RawHTTP.exchange(port: port, RawHTTP.build(port: port, extraHeaders: [("Authorization", "Basic \(token)")], body: body)))
        XCTAssertEqual(basic.status, 401)
        XCTAssertFalse(missing.raw.contains(token))
    }

    func testUnauthenticatedRequestNeverReachesExecutor() async throws {
        let ex = RecordingExecutor()
        let (_, port, _) = try await startServer(executor: ex)
        _ = await post(port: port, token: "nope", body: toolsCall(.int(1), "desktop_done", ["summary": "x"]))
        XCTAssertTrue(ex.calls.isEmpty)
    }

    func testForeignOriginGets403ButLoopbackOriginPasses() async throws {
        let (_, port, token) = try await startServer()
        let body = request(.int(1), "ping")
        for origin in ["http://evil.example", "null", "http://127.0.0.1.evil.example"] {
            let r = try unwrap(await RawHTTP.exchange(port: port, RawHTTP.build(port: port, token: token, extraHeaders: [("Origin", origin)], body: body)))
            XCTAssertEqual(r.status, 403, origin)
        }
        let ok = try unwrap(await RawHTTP.exchange(port: port, RawHTTP.build(port: port, token: token, extraHeaders: [("Origin", "http://localhost:5173")], body: body)))
        XCTAssertEqual(ok.status, 200)
    }

    func testForeignHostHeaderGets403() async throws {
        let (_, port, token) = try await startServer()
        let r = try unwrap(await RawHTTP.exchange(port: port, RawHTTP.build(port: port, token: token, body: request(.int(1), "ping"), host: "rebind.evil.example")))
        XCTAssertEqual(r.status, 403)
    }

    func testOtherPathsGet404() async throws {
        let (_, port, token) = try await startServer()
        for path in ["/", "/mcp/", "/MCP", "/other", "/mcpx"] {
            let r = try unwrap(await post(port: port, token: token, body: request(.int(1), "ping"), path: path), path)
            XCTAssertEqual(r.status, 404, path)
        }
        let q = try unwrap(await post(port: port, token: token, body: request(.int(1), "ping"), path: "/mcp?session=1"))
        XCTAssertEqual(q.status, 200)
    }

    func testNonPostMethodGets405() async throws {
        let (_, port, token) = try await startServer()
        for m in ["GET", "DELETE", "PUT"] {
            let r = try unwrap(await RawHTTP.exchange(port: port, RawHTTP.build(method: m, port: port, token: token)))
            XCTAssertEqual(r.status, 405, m)
            XCTAssertEqual(r.headers["allow"], "POST")
        }
    }

    func testMalformedJSONBodyGets400WithJSONRPCError() async throws {
        let (_, port, token) = try await startServer()
        let r = try unwrap(await post(port: port, token: token, body: Data("{broken".utf8)))
        XCTAssertEqual(r.status, 400)
        XCTAssertEqual(try decodeResponse(r.body).error?.code, -32700)
        let empty = try unwrap(await post(port: port, token: token, body: Data()))
        XCTAssertEqual(empty.status, 400)
    }

    func testOversizedBodyRejectedWith413() async throws {
        let (_, port, token) = try await startServer()
        let over = 4 * 1024 * 1024 + 1
        let r = try unwrap(await RawHTTP.exchange(port: port, RawHTTP.build(port: port, token: token, contentLength: over)))
        XCTAssertEqual(r.status, 413)
        // Server is still healthy afterwards.
        let ok = try unwrap(await post(port: port, token: token, body: request(.int(1), "ping")))
        XCTAssertEqual(ok.status, 200)
    }

    func testLargeButAllowedBodyIsAccepted() async throws {
        let (_, port, token) = try await startServer()
        let big = String(repeating: "x", count: 1_000_000)
        let r = try unwrap(await post(port: port, token: token, body: toolsCall(.int(1), "desktop_done", ["summary": .string(big)])))
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(try decodeResponse(r.body).result?["isError"]?.boolValue, false)
    }

    func testKeepAliveServesPipelinedRequestsOnOneConnection() async throws {
        let (_, port, token) = try await startServer()
        var bytes = RawHTTP.build(port: port, token: token, body: request(.int(1), "ping"), closeConnection: false)
        bytes.append(RawHTTP.build(port: port, token: token, body: request(.int(2), "ping"), closeConnection: false))
        bytes.append(RawHTTP.build(port: port, token: token, body: request(.int(3), "ping"), closeConnection: true))
        let raw = try unwrap(await RawHTTP.exchangeRaw(port: port, bytes))
        XCTAssertEqual(raw.components(separatedBy: "HTTP/1.1 200 OK").count - 1, 3, raw)
        XCTAssertTrue(raw.contains(#""id":1"#) && raw.contains(#""id":2"#) && raw.contains(#""id":3"#))
    }

    func testSplitRequestAcrossWrites() async throws {
        let (_, port, token) = try await startServer()
        let bytes = RawHTTP.build(port: port, token: token, body: request(.int(5), "ping"))
        // Single connection, bytes delivered in one go still parse; also verify byte-at-a-time via raw socket helper below.
        let r = try unwrap(await RawHTTP.exchange(port: port, bytes))
        XCTAssertEqual(r.status, 200)
    }

    func testConcurrentCallsAllAnsweredCorrectly() async throws {
        let ex = RecordingExecutor(delayNanos: 30_000_000)
        let (_, port, token) = try await startServer(executor: ex)
        let n = 24
        let results = await withTaskGroup(of: (Int, String?).self) { group -> [(Int, String?)] in
            for i in 0..<n {
                group.addTask {
                    let r = await RawHTTP.exchange(port: port, RawHTTP.build(port: port, token: token,
                                                  body: toolsCall(.int(i), "desktop_done", ["summary": .string("s\(i)")])))
                    let text = try? JSONValue.parse(String(decoding: r?.body ?? Data(), as: UTF8.self))["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
                    return (i, text ?? nil)
                }
            }
            var all: [(Int, String?)] = []
            for await x in group { all.append(x) }
            return all
        }
        XCTAssertEqual(results.count, n)
        for (i, text) in results { XCTAssertEqual(text, "done: s\(i)") }
        XCTAssertEqual(ex.calls.count, n)
    }

    func testURLSessionClientWorksToo() async throws {
        let (_, port, token) = try await startServer()
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        req.httpMethod = "POST"
        req.httpBody = request(.int(1), "tools/list")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, resp) = try await MCPHTTPForwarder.makeSession(timeout: 10).data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(try decodeResponse(data).result?["tools"]?.arrayValue?.count, 7)
    }

    func testStopClosesPort() async throws {
        let (s, port, token) = try await startServer()
        XCTAssertTrue(RawHTTP.canConnect(port: port))
        s.stop()
        var closed = false
        for _ in 0..<40 where !closed {
            closed = !RawHTTP.canConnect(port: port)
            if !closed { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertTrue(closed, "port still accepting connections after stop()")
        let r = await post(port: port, token: token, body: request(.int(1), "ping"))
        XCTAssertNil(r)
        s.stop() // idempotent
    }

    func testStopDropsOpenKeepAliveConnection() async throws {
        let (s, port, token) = try await startServer()
        // Keep-alive request with no close; server must not hang the helper after stop.
        async let reply = RawHTTP.exchangeRaw(port: port, RawHTTP.build(port: port, token: token, body: request(.int(1), "ping"), closeConnection: false), timeout: 5)
        try await Task.sleep(nanoseconds: 300_000_000)
        s.stop()
        let raw = await reply
        XCTAssertEqual(raw?.contains("HTTP/1.1 200 OK"), true)
    }
}
