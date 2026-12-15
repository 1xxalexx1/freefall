import XCTest
@testable import MCP

final class HTTPParserTests: XCTestCase {
    private func req(_ body: String = "", extra: String = "", lengthOverride: String? = nil) -> Data {
        Data("POST /mcp?x=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\(extra)Content-Length: \(lengthOverride ?? "\(body.utf8.count)")\r\n\r\n\(body)".utf8)
    }

    func testCompleteRequestParsedWithConsumedCount() throws {
        let data = req("hello")
        guard case .complete(let r, let consumed) = HTTPRequestParser.parse(data, maxBodyBytes: 100) else { return XCTFail() }
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/mcp")
        XCTAssertEqual(r.target, "/mcp?x=1")
        XCTAssertEqual(r.headers["host"], "127.0.0.1")
        XCTAssertEqual(r.body, Data("hello".utf8))
        XCTAssertEqual(consumed, data.count)
    }

    func testIncompleteHeaderAndSplitBody() {
        let data = req("0123456789")
        for cut in [5, data.count - 11, data.count - 1] {
            XCTAssertEqual(HTTPRequestParser.parse(data.prefix(cut), maxBodyBytes: 100), .incomplete, "cut \(cut)")
        }
        guard case .complete = HTTPRequestParser.parse(data, maxBodyBytes: 100) else { return XCTFail() }
    }

    func testPipelinedRequestsLeaveRemainder() throws {
        var data = req("aa")
        let first = data.count
        data.append(req("bbb"))
        guard case .complete(let r1, let c1) = HTTPRequestParser.parse(data, maxBodyBytes: 100) else { return XCTFail() }
        XCTAssertEqual(c1, first)
        XCTAssertEqual(r1.body, Data("aa".utf8))
        guard case .complete(let r2, _) = HTTPRequestParser.parse(Data(data.dropFirst(c1)), maxBodyBytes: 100) else { return XCTFail() }
        XCTAssertEqual(r2.body, Data("bbb".utf8))
    }

    func testBodyLimitBoundary() {
        let limit = 4 * 1024 * 1024
        XCTAssertEqual(HTTPRequestParser.parse(req(lengthOverride: "\(limit)"), maxBodyBytes: limit), .incomplete)
        XCTAssertEqual(HTTPRequestParser.parse(req(lengthOverride: "\(limit + 1)"), maxBodyBytes: limit),
                       .rejected(.init(status: 413, reason: "Request body too large")))
        XCTAssertEqual(HTTPRequestParser.parse(req(lengthOverride: "99999999999999999999999"), maxBodyBytes: limit).rejectedStatus, 413)
    }

    func testRejections() {
        XCTAssertEqual(HTTPRequestParser.parse(req(lengthOverride: "abc"), maxBodyBytes: 10).rejectedStatus, 400)
        XCTAssertEqual(HTTPRequestParser.parse(req(lengthOverride: "-1"), maxBodyBytes: 10).rejectedStatus, 400)
        XCTAssertEqual(HTTPRequestParser.parse(req(extra: "Content-Length: 7\r\n", lengthOverride: "3"), maxBodyBytes: 10).rejectedStatus, 400)
        XCTAssertEqual(HTTPRequestParser.parse(req(extra: "Transfer-Encoding: chunked\r\n"), maxBodyBytes: 10).rejectedStatus, 501)
        XCTAssertEqual(HTTPRequestParser.parse(Data("GARBAGE\r\n\r\n".utf8), maxBodyBytes: 10).rejectedStatus, 400)
        XCTAssertEqual(HTTPRequestParser.parse(Data("GET / HTTP/2.0\r\n\r\n".utf8), maxBodyBytes: 10).rejectedStatus, 505)
        XCTAssertEqual(HTTPRequestParser.parse(Data("GET / HTTP/1.1\r\nbadheader\r\n\r\n".utf8), maxBodyBytes: 10).rejectedStatus, 400)
        XCTAssertEqual(HTTPRequestParser.parse(Data(repeating: 0x41, count: 20_000), maxBodyBytes: 10).rejectedStatus, 431)
    }

    func testMissingContentLengthMeansEmptyBody() {
        guard case .complete(let r, _) = HTTPRequestParser.parse(Data("GET /mcp HTTP/1.1\r\nHost: x\r\n\r\n".utf8), maxBodyBytes: 10) else { return XCTFail() }
        XCTAssertTrue(r.body.isEmpty)
    }

    func testResponseSerialization() {
        let s = String(decoding: HTTPResponse.json(Data("{}".utf8)).serialized(), as: UTF8.self)
        XCTAssertTrue(s.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(s.contains("Content-Length: 2\r\n"))
        XCTAssertTrue(s.hasSuffix("\r\n\r\n{}"))
    }

    // MARK: Security helpers

    func testConstantTimeEquals() {
        XCTAssertTrue(MCPSecurity.constantTimeEquals("abc", "abc"))
        XCTAssertTrue(MCPSecurity.constantTimeEquals("", ""))
        XCTAssertFalse(MCPSecurity.constantTimeEquals("abc", "abd"))
        XCTAssertFalse(MCPSecurity.constantTimeEquals("abc", "abcd"))
        XCTAssertFalse(MCPSecurity.constantTimeEquals("abc", ""))
        XCTAssertFalse(MCPSecurity.constantTimeEquals(String(repeating: "a", count: 256), ""))
    }

    func testTokenIs64HexAndUnique() throws {
        let a = try XCTUnwrap(MCPSecurity.makeToken()), b = try XCTUnwrap(MCPSecurity.makeToken())
        XCTAssertEqual(a.count, 64)
        XCTAssertTrue(a.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertNotEqual(a, b)
    }

    func testBearerParsing() {
        XCTAssertEqual(MCPSecurity.bearerToken(from: "Bearer abc"), "abc")
        XCTAssertEqual(MCPSecurity.bearerToken(from: "bearer abc"), "abc")
        XCTAssertNil(MCPSecurity.bearerToken(from: "Basic abc"))
        XCTAssertNil(MCPSecurity.bearerToken(from: "Bearer"))
        XCTAssertNil(MCPSecurity.bearerToken(from: nil))
    }

    func testLoopbackChecks() {
        for ok in ["http://127.0.0.1:3000", "http://localhost", "http://[::1]:80", "https://LOCALHOST:1"] {
            XCTAssertTrue(MCPSecurity.isLoopbackOrigin(ok), ok)
        }
        for bad in ["null", "http://evil.example", "http://127.0.0.1.evil.example", "http://192.168.1.2", "", "file://"] {
            XCTAssertFalse(MCPSecurity.isLoopbackOrigin(bad), bad)
        }
        for ok in ["127.0.0.1:5000", "localhost", "localhost:8080", "[::1]", "[::1]:9", "127.0.0.1"] {
            XCTAssertTrue(MCPSecurity.isLoopbackHostHeader(ok), ok)
        }
        for bad in [
            "evil.example", "evil.example:80", "127.0.0.1.evil.example", "10.0.0.1:5",
            "[::1].evil.com", "[::1]:abc", "[::1]:", "[::1]:99999",
            "localhost:abc", "localhost:", "127.0.0.1:notaport", "127.0.0.1:0",
        ] {
            XCTAssertFalse(MCPSecurity.isLoopbackHostHeader(bad), bad)
        }
    }
}

private extension HTTPParseOutcome {
    var rejectedStatus: Int? { if case .rejected(let r) = self { r.status } else { nil } }
}
