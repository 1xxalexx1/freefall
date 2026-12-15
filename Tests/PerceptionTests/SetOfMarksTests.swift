import XCTest
import CoreGraphics
import CoreText
import ImageIO
import FreefallCore
@testable import Perception

final class SetOfMarksTests: XCTestCase {
    /// White canvas with big black words, drawn via CoreText. Origins are top-left based.
    static func render(words: [(String, Double, Double)], width: Int = 1000, height: Int = 600) -> PixelBuffer {
        var buf = PixelBuffer(width: width, height: height, r: 255, g: 255, b: 255)
        buf.bytes.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 64, nil)
            for (text, x, topY) in words {
                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
                ctx.textPosition = CGPoint(x: x, y: Double(height) - topY - 64)
                CTLineDraw(line, ctx)
            }
        }
        return buf
    }

    func testComposeWithFakeBoxesNumbersAndDraws() {
        let frame = PixelBuffer(width: 300, height: 200, r: 255, g: 255, b: 255)
        let boxes = [OCRBox(text: "Second", rect: Rect(x: 50, y: 120, width: 80, height: 20)),
                     OCRBox(text: "First", rect: Rect(x: 60, y: 40, width: 80, height: 20)),
                     OCRBox(text: "  ", rect: Rect(x: 0, y: 0, width: 10, height: 10))]
        let (img, marks) = SetOfMarksComposer().compose(frame: frame, ocr: boxes, gridStep: 100)
        XCTAssertEqual(marks.map(\.text), ["First", "Second"])
        XCTAssertEqual(marks.map(\.id), [1, 2])
        XCTAssertEqual(marks[0].center, Point(x: 100, y: 50))
        XCTAssertNotEqual(img.bytes, frame.bytes)
        XCTAssertEqual(frame.pixel(x: 60, y: 40).r, 255, "input untouched")
        // Box outline is red on the left edge of the first box.
        let p = img.pixel(x: 60, y: 50)
        XCTAssertTrue(p.r > 200 && p.g < 80, "expected red outline, got \(p)")
    }

    func testRetinaPixelsMapToExactGlobalPoints() {
        // 2x Retina capture of a 400x300pt window at (1440, 25) on a secondary display -> 800x600 px frame.
        let frame = PixelBuffer(width: 800, height: 600, r: 255, g: 255, b: 255)
        let window = Rect(x: 1440, y: 25, width: 400, height: 300)
        let box = OCRBox(text: "Save", rect: Rect(x: 200, y: 100, width: 80, height: 40))
        let (_, marks) = SetOfMarksComposer().compose(frame: frame, ocr: [box], windowFrame: window)
        XCTAssertEqual(marks.count, 1)
        XCTAssertEqual(marks[0].rect, Rect(x: 1540, y: 75, width: 40, height: 20))
        XCTAssertEqual(marks[0].center, Point(x: 1560, y: 85))
        // Without a window frame the marks stay in pixels.
        let (_, px) = SetOfMarksComposer().compose(frame: frame, ocr: [box])
        XCTAssertEqual(px[0].rect, box.rect)
    }

    func testDownscaledCaptureMapsToGlobalPoints() {
        // 2560x1600pt window captured at 1280x800 px (0.5 px/pt), window at negative x (display left of main).
        let window = Rect(x: -2560, y: 0, width: 2560, height: 1600)
        let r = SetOfMarksComposer.globalRect(Rect(x: 640, y: 400, width: 10, height: 10), frameWidth: 1280, frameHeight: 800,
                                              windowFrame: window)
        XCTAssertEqual(r, Rect(x: -1280, y: 800, width: 20, height: 20))
    }

    func testRealVisionOCRFindsWordsAndAnnotates() async throws {
        let frame = Self.render(words: [("Export", 60, 60), ("Cancel", 60, 250), ("Share", 560, 150)])
        let boxes: [OCRBox]
        do { boxes = try await VisionOCRRecognizer().recognize(in: frame) }
        catch { throw XCTSkip("Vision OCR unavailable in this environment: \(error)") }
        if boxes.isEmpty { throw XCTSkip("Vision OCR returned nothing headlessly") }

        let (annotated, marks) = SetOfMarksComposer().compose(frame: frame, ocr: boxes, gridStep: 100)
        for word in ["Export", "Cancel", "Share"] {
            let m = marks.first { $0.text.localizedCaseInsensitiveContains(word) }
            XCTAssertNotNil(m, "no mark for \(word); got \(marks.map(\.text))")
            if let m, let expected = [("Export", 60.0, 60.0), ("Cancel", 60, 250), ("Share", 560, 150)].first(where: { $0.0 == word }) {
                // mark centre should sit inside the region where the word was drawn (generous box)
                XCTAssertTrue(abs(m.center.x - (expected.1 + 100)) < 150 && abs(m.center.y - (expected.2 + 32)) < 60,
                              "\(word) centre \(m.center) far from drawn position")
            }
        }
        try Self.writePNG(annotated, to: "/tmp/freefall-som-sample.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/tmp/freefall-som-sample.png"))
    }

    static func writePNG(_ buf: PixelBuffer, to path: String) throws {
        try buf.withCGImage { img in
            let url = URL(fileURLWithPath: path) as CFURL
            guard let d = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil) else { throw PerceptionError.encodingFailed("png dest") }
            CGImageDestinationAddImage(d, img, nil)
            guard CGImageDestinationFinalize(d) else { throw PerceptionError.encodingFailed("png finalize") }
        }
    }
}
