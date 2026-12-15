import XCTest
@testable import MCP
import FreefallCore

final class JSONRPCCodecTests: XCTestCase {
    func testRequestRoundTripIntAndStringIDs() throws {
        for id in [JSONRPCID.int(7), .string("abc-1")] {
            let req = JSONRPCRequest(id: id, method: "tools/list", params: ["cursor": "x"])
            let data = try JSONEncoder().encode(req)
            XCTAssertEqual(try JSONDecoder().decode(JSONRPCRequest.self, from: data), req)
            XCTAssertEqual(try JSONRPCMessage.decode(data), .request(req))
        }
    }

    func testNotificationRoundTripAndNoIDOnWire() throws {
        let n = JSONRPCNotification(method: "notifications/initialized")
        let data = try JSONRPCMessage.notification(n).encoded()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("\"id\""))
        XCTAssertFalse(text.contains("params"))
        XCTAssertEqual(try JSONRPCMessage.decode(data), .notification(n))
    }

    func testResponseResultAndErrorRoundTrip() throws {
        let ok = JSONRPCResponse(id: .int(1), result: ["a": [1, 2, "x"]])
        XCTAssertEqual(try JSONRPCMessage.decode(try ok.encoded()), .response(ok))
        let err = JSONRPCResponse(id: .string("q"), error: JSONRPCError(code: -32000, message: "boom", data: ["k": true]))
        XCTAssertEqual(try JSONRPCMessage.decode(try err.encoded()), .response(err))
        let nullID = JSONRPCResponse(id: nil, error: .parseError())
        let text = String(decoding: try nullID.encoded(), as: UTF8.self)
        XCTAssertTrue(text.contains("\"id\":null"), text)
        XCTAssertEqual(try JSONRPCMessage.decode(try nullID.encoded()), .response(nullID))
    }

    func testResultNullIsStillAResult() throws {
        let r = try decodeResponse(Data(#"{"jsonrpc":"2.0","id":3,"result":null}"#.utf8))
        XCTAssertEqual(r.result, JSONValue.null)
        XCTAssertNil(r.error)
    }

    func testStandardErrorCodes() {
        XCTAssertEqual(JSONRPCError.parseError().code, -32700)
        XCTAssertEqual(JSONRPCError.invalidRequest().code, -32600)
        XCTAssertEqual(JSONRPCError.methodNotFound("x").code, -32601)
        XCTAssertEqual(JSONRPCError.invalidParams().code, -32602)
        XCTAssertEqual(JSONRPCError.internalError().code, -32603)
    }

    func testDecodeRejectsGarbage() {
        func code(_ s: String) -> Int? {
            do { _ = try JSONRPCMessage.decode(Data(s.utf8)); return nil } catch { return (error as? JSONRPCError)?.code }
        }
        XCTAssertEqual(code("{not json"), -32700)
        XCTAssertEqual(code(""), -32700)
        XCTAssertEqual(code("[1,2]"), -32600)               // batch
        XCTAssertEqual(code("42"), -32600)
        XCTAssertEqual(code(#"{"id":1,"method":"x"}"#), -32600)                       // no jsonrpc
        XCTAssertEqual(code(#"{"jsonrpc":"1.0","id":1,"method":"x"}"#), -32600)
        XCTAssertEqual(code(#"{"jsonrpc":"2.0","id":true,"method":"x"}"#), -32600)    // bad id type
        XCTAssertEqual(code(#"{"jsonrpc":"2.0","id":1.5,"method":"x"}"#), -32600)
        XCTAssertEqual(code(#"{"jsonrpc":"2.0","id":null,"method":"x"}"#), -32600)
        XCTAssertEqual(code(#"{"jsonrpc":"2.0","id":1,"method":7}"#), -32600)
        XCTAssertEqual(code(#"{"jsonrpc":"2.0","id":1,"method":"x","params":5}"#), -32600)
        XCTAssertEqual(code(#"{"jsonrpc":"2.0"}"#), -32600)
    }

    func testStringContainingNewlinesStaysOnOneLine() throws {
        let r = JSONRPCResponse(id: .int(1), result: ["t": "a\nb\r\nc"])
        let data = try r.encoded()
        XCTAssertFalse(data.contains(0x0A))
        XCTAssertEqual(try decodeResponse(data).result?["t"]?.stringValue, "a\nb\r\nc")
    }

    // MARK: Framing

    func testFramerSplitChunks() {
        var f = LineFramer()
        XCTAssertEqual(f.push(Data(#"{"a":"#.utf8)), [])
        XCTAssertEqual(f.push(Data("1}\n{\"b\"".utf8)), [Data(#"{"a":1}"#.utf8)])
        XCTAssertEqual(f.pendingByteCount, 4)
        XCTAssertEqual(f.push(Data(":2}\n".utf8)), [Data(#"{"b":2}"#.utf8)])
        XCTAssertEqual(f.pendingByteCount, 0)
    }

    func testFramerSplitInsideMultibyteCharacter() {
        let bytes = Array("{\"t\":\"čaj ☕\"}\n".utf8)
        var f = LineFramer()
        var lines: [Data] = []
        for b in bytes { lines += f.push(Data([b])) }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(String(decoding: lines[0], as: UTF8.self), "{\"t\":\"čaj ☕\"}")
    }

    func testFramerManyLinesCRLFAndBlankLines() {
        var f = LineFramer()
        let lines = f.push(Data("a\r\n\n  \nb\nc\n".utf8))
        XCTAssertEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["a", "b", "c"])
    }

    func testFramerFlushReturnsUnterminatedTail() {
        var f = LineFramer()
        XCTAssertEqual(f.push(Data("x\ntail".utf8)).count, 1)
        XCTAssertEqual(f.flush().map { String(decoding: $0, as: UTF8.self) }, "tail")
        XCTAssertNil(f.flush())
    }

    func testFrameAppendsNewline() {
        XCTAssertEqual(LineFramer.frame(Data("x".utf8)), Data("x\n".utf8))
    }
}
