import XCTest
import SwiftUI
import FreefallCore
@testable import Overlay

@MainActor
final class OverlaySnapshotTests: XCTestCase {
    private let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Parses the IHDR chunk; returns nil unless the data is a PNG with a
    /// valid signature.
    private func pngDimensions(_ data: Data) -> (width: Int, height: Int)? {
        guard data.count >= 24 else { return nil }
        let start = data.startIndex
        for (i, byte) in pngSignature.enumerated() where data[start + i] != byte {
            return nil
        }
        let ihdr: [UInt8] = [0x49, 0x48, 0x44, 0x52] // "IHDR"
        for (i, byte) in ihdr.enumerated() where data[start + 12 + i] != byte {
            return nil
        }
        func bigEndian(_ offset: Int) -> Int {
            (0..<4).reduce(0) { acc, i in (acc << 8) + Int(data[start + offset + i]) }
        }
        return (bigEndian(16), bigEndian(20))
    }

    func testDemoSnapshotProducesValidPNG() throws {
        let size = Size(width: OverlayDemo.screenFrame.width, height: OverlayDemo.screenFrame.height)
        let data = try OverlaySnapshotRenderer.pngData(
            items: OverlayDemo.items,
            pixelSize: size,
            backdropColor: Color(white: 0.12)
        )
        XCTAssertGreaterThan(data.count, 0)
        XCTAssertEqual(Array(data.prefix(8)), pngSignature)
        let dimensions = pngDimensions(data)
        XCTAssertNotNil(dimensions)
        XCTAssertEqual(dimensions?.width, Int(size.width))
        XCTAssertEqual(dimensions?.height, Int(size.height))
    }

    func testWritePNGToURLWritesValidFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("freefall-overlay-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try OverlaySnapshotRenderer.writePNG(
            items: OverlayDemo.items,
            pixelSize: Size(width: 800, height: 600),
            backdropColor: Color.black,
            to: url
        )

        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(8)), pngSignature)
        let dimensions = pngDimensions(data)
        XCTAssertEqual(dimensions?.width, 800)
        XCTAssertEqual(dimensions?.height, 600)
    }

    func testEmptyItemListStillRendersBackdrop() throws {
        let data = try OverlaySnapshotRenderer.pngData(
            items: [],
            pixelSize: Size(width: 320, height: 200),
            backdropColor: Color.black
        )
        let dimensions = pngDimensions(data)
        XCTAssertEqual(dimensions?.width, 320)
        XCTAssertEqual(dimensions?.height, 200)
    }

    func testInvalidPixelSizeThrows() {
        XCTAssertThrowsError(
            try OverlaySnapshotRenderer.pngData(items: OverlayDemo.items, pixelSize: Size(width: 0, height: 100))
        ) { error in
            XCTAssertEqual(error as? OverlayRenderError, .invalidSize)
        }
    }
}
