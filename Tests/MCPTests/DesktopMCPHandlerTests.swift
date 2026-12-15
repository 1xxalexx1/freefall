import XCTest
@testable import MCP
import FreefallCore

final class DesktopMCPHandlerTests: XCTestCase {
    private func makeHandler() -> (DesktopMCPHandler, RecordingExecutor) {
        let ex = RecordingExecutor()
        return (DesktopMCPHandler(executor: ex), ex)
    }

    func testInitializeEchoesSupportedVersion() async throws {
        let (h, _) = makeHandler()
        for v in DesktopMCPHandler.supportedProtocolVersions {
            let r = try decodeResponse(await h.handle(line: request(.int(1), "initialize", ["protocolVersion": .string(v), "capabilities": [:]])))
            XCTAssertEqual(r.id, .int(1))
            let result = try XCTUnwrap(r.result)
            XCTAssertEqual(result["protocolVersion"]?.stringValue, v)
            XCTAssertEqual(result["capabilities"]?["tools"], JSONValue.object([:]))
            XCTAssertEqual(result["serverInfo"]?["name"]?.stringValue, "freefall-desktop")
            XCTAssertNotNil(result["serverInfo"]?["version"]?.stringValue)
        }
    }

    func testInitializeFallsBackForUnknownVersion() async throws {
        let (h, _) = makeHandler()
        let r = try decodeResponse(await h.handle(line: request(.string("i"), "initialize", ["protocolVersion": "1999-01-01"])))
        XCTAssertEqual(r.id, .string("i"))
        XCTAssertEqual(r.result?["protocolVersion"]?.stringValue, "2025-03-26")
    }

    func testInitializeWithoutParamsIsInvalidParams() async throws {
        let (h, _) = makeHandler()
        let r = try decodeResponse(await h.handle(line: request(.int(1), "initialize")))
        XCTAssertEqual(r.error?.code, -32602)
    }

    func testInitializedAndCancelledNotificationsProduceNoResponse() async throws {
        let (h, ex) = makeHandler()
        let a = await h.handle(line: notification("notifications/initialized"))
        XCTAssertNil(a)
        let b = await h.handle(line: notification("notifications/cancelled", ["requestId": 5, "reason": "user"]))
        XCTAssertNil(b)
        let c = await h.handle(line: notification("notifications/something/unknown"))
        XCTAssertNil(c)
        XCTAssertTrue(ex.calls.isEmpty)
    }

    func testClientResponsesAreIgnored() async {
        let (h, _) = makeHandler()
        let out = await h.handle(line: Data(#"{"jsonrpc":"2.0","id":9,"result":{}}"#.utf8))
        XCTAssertNil(out)
    }

    func testPing() async throws {
        let (h, _) = makeHandler()
        let r = try decodeResponse(await h.handle(line: request(.int(4), "ping")))
        XCTAssertEqual(r.id, .int(4))
        XCTAssertEqual(r.result, JSONValue.object([:]))
    }

    func testToolsListHasAllSixToolsWithSchemas() async throws {
        let (h, _) = makeHandler()
        let r = try decodeResponse(await h.handle(line: request(.int(2), "tools/list")))
        let tools = try XCTUnwrap(r.result?["tools"]?.arrayValue)
        XCTAssertEqual(tools.count, 7)
        XCTAssertEqual(tools.compactMap { $0["name"]?.stringValue }, DesktopToolRegistry.toolNames)
        for t in tools {
            XCTAssertFalse(t["description"]?.stringValue?.isEmpty ?? true)
            XCTAssertEqual(t["inputSchema"]?["type"]?.stringValue, "object")
        }
        let observe = try XCTUnwrap(tools.first { $0["name"]?.stringValue == "desktop_observe" })
        XCTAssertEqual(observe["inputSchema"]?["required"], ["mode"])
    }

    func testToolsCallEveryToolReachesExecutorWithDecodedCall() async throws {
        let (h, ex) = makeHandler()
        let samples = try sampleToolCalls()
        XCTAssertEqual(samples.count, 7)
        for (i, s) in samples.enumerated() {
            let r = try decodeResponse(await h.handle(line: toolsCall(.int(i), s.name, s.arguments)))
            XCTAssertNil(r.error, s.name)
            XCTAssertEqual(r.result?["isError"]?.boolValue, false, s.name)
            XCTAssertEqual(r.result?["content"]?.arrayValue?.first?["type"]?.stringValue != nil, true)
        }
        XCTAssertEqual(ex.calls, samples.map(\.expected))
    }

    func testObserveReturnsTextAndImageContent() async throws {
        let (h, _) = makeHandler()
        let r = try decodeResponse(await h.handle(line: toolsCall(.int(1), "desktop_observe", ["mode": "ax"])))
        let content = try XCTUnwrap(r.result?["content"]?.arrayValue)
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"]?.stringValue, "text")
        XCTAssertEqual(content[0]["text"]?.stringValue, "active app: Finder")
        XCTAssertEqual(content[1]["type"]?.stringValue, "image")
        XCTAssertEqual(content[1]["mimeType"]?.stringValue, "image/jpeg")
        XCTAssertEqual(content[1]["data"]?.stringValue, "/9j/AAAA")
    }

    func testToolsCallWithoutArgumentsForArglessTool() async throws {
        let (h, ex) = makeHandler()
        let r = try decodeResponse(await h.handle(line: toolsCall(.int(1), "desktop_clear_annotations")))
        XCTAssertEqual(r.result?["isError"]?.boolValue, false)
        XCTAssertEqual(ex.calls, [.clearAnnotations])
    }

    func testExecutorErrorBecomesIsErrorResult() async throws {
        let h = DesktopMCPHandler(executor: NullDesktopExecutor())
        let r = try decodeResponse(await h.handle(line: toolsCall(.int(1), "desktop_done", ["summary": "x"])))
        XCTAssertNil(r.error)
        XCTAssertEqual(r.result?["isError"]?.boolValue, true)
        XCTAssertEqual(r.result?["content"]?.arrayValue?.first?["text"]?.stringValue, "Freefall app is not running")
    }

    func testUnknownMethod() async throws {
        let (h, _) = makeHandler()
        let r = try decodeResponse(await h.handle(line: request(.int(3), "resources/list")))
        XCTAssertEqual(r.id, .int(3))
        XCTAssertEqual(r.error?.code, -32601)
    }

    func testInvalidParams() async throws {
        let (h, ex) = makeHandler()
        let cases: [Data] = [
            request(.int(1), "tools/call"),                                           // no params
            request(.int(1), "tools/call", ["arguments": [:]]),                       // no name
            request(.int(1), "tools/call", ["name": 5]),                              // name wrong type
            request(.int(1), "tools/call", ["name": "desktop_done", "arguments": "x"]), // args not object
            request(.int(1), "tools/call", ["name": "desktop_does_not_exist"]),       // unknown tool
        ]
        for c in cases {
            let r = try decodeResponse(await h.handle(line: c))
            XCTAssertEqual(r.error?.code, -32602, String(decoding: c, as: UTF8.self))
        }
        XCTAssertTrue(ex.calls.isEmpty)
    }

    func testToolArgumentDecodeErrorsAreIsErrorResultsNotProtocolErrors() async throws {
        let (h, ex) = makeHandler()
        let bad: [(String, JSONValue)] = [
            ("desktop_observe", ["mode": "telepathy"]),
            ("desktop_observe", [:]),
            ("desktop_act_batch", ["steps": []]),
            ("desktop_act_batch", ["steps": [["action": "wait", "ms": 1], ["action": "wait", "ms": 1], ["action": "wait", "ms": 1],
                                              ["action": "wait", "ms": 1], ["action": "wait", "ms": 1], ["action": "wait", "ms": 1],
                                              ["action": "wait", "ms": 1]]]),
            ("desktop_act_batch", ["steps": [["action": "levitate"]]]),
            ("desktop_done", [:]),
        ]
        for (name, args) in bad {
            let r = try decodeResponse(await h.handle(line: toolsCall(.int(1), name, args)))
            XCTAssertNil(r.error, name)
            XCTAssertEqual(r.result?["isError"]?.boolValue, true, name)
            let text = r.result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            XCTAssertFalse(text.isEmpty, name)
        }
        XCTAssertTrue(ex.calls.isEmpty)
        let r = try decodeResponse(await h.handle(line: toolsCall(.int(2), "desktop_act_batch", ["steps": []])))
        XCTAssertTrue(r.result?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("1-6") == true)
    }

    func testUndecodableLineYieldsErrorResponseWithNullID() async throws {
        let (h, _) = makeHandler()
        let r = try decodeResponse(await h.handle(line: Data("{nope".utf8)))
        XCTAssertNil(r.id)
        XCTAssertEqual(r.error?.code, -32700)
        let r2 = try decodeResponse(await h.handle(line: Data("[]".utf8)))
        XCTAssertEqual(r2.error?.code, -32600)
    }
}
