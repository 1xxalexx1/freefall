import XCTest
@testable import Backends

final class SSEParserTests: XCTestCase {
    func testSimpleEventWithNameAndData() {
        var p = SSEParser()
        let out = p.feed("event: message_start\ndata: {\"a\":1}\n\n")
        XCTAssertEqual(out, [SSEEvent(event: "message_start", data: "{\"a\":1}")])
    }

    func testFragmentedChunksMidFieldAndMidLine() {
        var p = SSEParser()
        var out: [SSEEvent] = []
        for chunk in ["ev", "ent: fo", "o\nda", "ta: hel", "lo wor", "ld\n", "\nda", "ta: second\n", "\n"] {
            out += p.feed(chunk)
        }
        XCTAssertEqual(out, [SSEEvent(event: "foo", data: "hello world"), SSEEvent(event: nil, data: "second")])
    }

    func testCRLFAndLoneCR() {
        var p = SSEParser()
        let out = p.feed("event: a\r\ndata: one\r\n\r\ndata: two\r\rdata: three\n\n")
        XCTAssertEqual(out.map(\.data), ["one", "two", "three"])
        XCTAssertEqual(out.first?.event, "a")
    }

    func testCRLFSplitAcrossChunks() {
        var p = SSEParser()
        var out: [SSEEvent] = []
        for chunk in ["data: x\r", "\n", "\r", "\ndata: y\r\n\r\n"] { out += p.feed(chunk) }
        XCTAssertEqual(out.map(\.data), ["x", "y"])
    }

    func testMultiLineDataJoinedWithNewline() {
        var p = SSEParser()
        let out = p.feed("data: line1\ndata: line2\ndata:\ndata: line4\n\n")
        XCTAssertEqual(out, [SSEEvent(event: nil, data: "line1\nline2\n\nline4")])
    }

    func testCommentsAndUnknownFieldsIgnoredAndNoSpaceAfterColon() {
        var p = SSEParser()
        let out = p.feed(": keep-alive\nid: 7\nretry: 100\nfoo: bar\ndata:nospace\n\n")
        XCTAssertEqual(out, [SSEEvent(event: nil, data: "nospace")])
    }

    func testBlankLineWithoutDataDispatchesNothingAndResetsEventName() {
        var p = SSEParser()
        XCTAssertTrue(p.feed("event: orphan\n\n").isEmpty)
        XCTAssertEqual(p.feed("data: x\n\n"), [SSEEvent(event: nil, data: "x")])
    }

    func testDoneSentinel() {
        var p = SSEParser()
        let out = p.feed("data: {\"x\":1}\n\ndata: [DONE]\n\n")
        XCTAssertEqual(out.count, 2)
        XCTAssertFalse(out[0].isDone)
        XCTAssertTrue(out[1].isDone)
    }

    func testFeedLineAndFinishFlushesUnterminatedEvent() {
        var p = SSEParser()
        XCTAssertTrue(p.feedLine("data: tail").isEmpty)
        XCTAssertEqual(p.finish(), [SSEEvent(event: nil, data: "tail")])
        XCTAssertTrue(p.finish().isEmpty)
    }

    func testUnicodeSplitAcrossLineBoundaryIsPreserved() {
        var p = SSEParser()
        XCTAssertEqual(p.feed("data: héllo ✓ 日本\n\n").first?.data, "héllo ✓ 日本")
    }
}
