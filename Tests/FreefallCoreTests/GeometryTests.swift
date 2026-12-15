import XCTest
@testable import FreefallCore

final class GeometryTests: XCTestCase {
    let conv = CoordinateConverter(primaryScreenHeight: 900)

    func testPointFlip() {
        XCTAssertEqual(conv.cgToAppKit(Point(x: 10, y: 0)), Point(x: 10, y: 900))
        XCTAssertEqual(conv.appKitToCG(Point(x: 10, y: 900)), Point(x: 10, y: 0))
    }

    func testRectFlip() {
        // 100pt tall rect at the top of the primary display.
        XCTAssertEqual(conv.cgToAppKit(Rect(x: 5, y: 0, width: 50, height: 100)), Rect(x: 5, y: 800, width: 50, height: 100))
    }

    func testRoundTripsIncludingDisplayAboveAndLeft() {
        // Secondary display above and left of the primary: CG y negative, x negative.
        let rects = [
            Rect(x: -1920, y: -1080, width: 1920, height: 1080),
            Rect(x: 0, y: 0, width: 1440, height: 900),
            Rect(x: 2000.5, y: 300.25, width: 12.5, height: 7),
        ]
        for r in rects {
            XCTAssertEqual(conv.appKitToCG(conv.cgToAppKit(r)), r)
            XCTAssertEqual(conv.cgToAppKit(conv.appKitToCG(r)), r)
            XCTAssertEqual(conv.appKitToCG(conv.cgToAppKit(r.center)), r.center)
        }
        let above = conv.cgToAppKit(Rect(x: -1920, y: -1080, width: 1920, height: 1080))
        XCTAssertEqual(above, Rect(x: -1920, y: 900, width: 1920, height: 1080))
        XCTAssertEqual(conv.cgToAppKit(Point(x: -5, y: -10)), Point(x: -5, y: 910))
    }

    func testCodable() throws {
        let r = Rect(x: 1, y: 2, width: 3, height: 4)
        XCTAssertEqual(try JSONDecoder().decode(Rect.self, from: JSONEncoder().encode(r)), r)
        XCTAssertEqual(SyntheticEventTag.value, 0x4652454546414C4C)
    }
}
