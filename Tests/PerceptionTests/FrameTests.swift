import XCTest
import ImageIO
import FreefallCore
@testable import Perception

final class DiffEngineTests: XCTestCase {
    let engine = PerceptualDiffEngine()

    func gradient(_ w: Int = 800, _ h: Int = 600) -> PixelBuffer {
        var b = PixelBuffer(width: w, height: h, r: 240, g: 240, b: 240)
        b.fill(Rect(x: 50, y: 50, width: 200, height: 100), r: 30, g: 60, b: 200)
        b.fill(Rect(x: 400, y: 300, width: 300, height: 200), r: 200, g: 40, b: 40)
        return b
    }

    func testIdenticalFramesSkip() {
        let a = gradient()
        let first = engine.diff(current: a, previous: nil)
        XCTAssertTrue(first.isFirstFrame)
        XCTAssertEqual(engine.shouldAttachImage(axRich: false, axUnchanged: false, diff: first), .full)
        let d = engine.diff(current: gradient(), previous: first.signature)
        XCTAssertEqual(d.changedRatio, 0)
        XCTAssertEqual(d.hashDistance, 0)
        XCTAssertNil(d.cropRect)
        XCTAssertEqual(engine.shouldAttachImage(axRich: false, axUnchanged: false, diff: d), .skip)
    }

    func testSmallChangeCropsAroundChange() throws {
        let base = engine.signature(of: gradient())
        var changed = gradient()
        let patch = Rect(x: 600, y: 80, width: 40, height: 40)
        changed.fill(patch, r: 0, g: 0, b: 0)
        let d = engine.diff(current: changed, previous: base)
        XCTAssertGreaterThan(d.changedRatio, 0)
        XCTAssertLessThan(d.changedRatio, 0.2)
        let crop = try XCTUnwrap(d.cropRect)
        XCTAssertLessThanOrEqual(crop.x, patch.x)
        XCTAssertLessThanOrEqual(crop.y, patch.y)
        XCTAssertGreaterThanOrEqual(crop.maxX, patch.maxX)
        XCTAssertGreaterThanOrEqual(crop.maxY, patch.maxY)
        XCTAssertLessThan(crop.width, 200)
        XCTAssertEqual(engine.shouldAttachImage(axRich: false, axUnchanged: false, diff: d), .crop(crop))
        // AX rich + unchanged always wins.
        XCTAssertEqual(engine.shouldAttachImage(axRich: true, axUnchanged: true, diff: d), .skip)
    }

    func testLargeChangeSendsFullFrame() {
        let base = engine.signature(of: gradient())
        var changed = gradient()
        changed.fill(Rect(x: 0, y: 0, width: 800, height: 600), r: 0, g: 0, b: 0)
        let d = engine.diff(current: changed, previous: base)
        XCTAssertGreaterThanOrEqual(d.changedRatio, 0.5)
        XCTAssertEqual(engine.shouldAttachImage(axRich: false, axUnchanged: false, diff: d), .full)
    }

    func testSizeChangeIsTreatedAsFirstFrame() {
        let base = engine.signature(of: gradient(800, 600))
        let d = engine.diff(current: gradient(640, 480), previous: base)
        XCTAssertTrue(d.isFirstFrame)
        XCTAssertEqual(engine.shouldAttachImage(axRich: false, axUnchanged: false, diff: d), .full)
    }

    func testSolidFrameLumaIsExact() {
        let sig = engine.signature(of: PixelBuffer(width: 1280, height: 800, r: 100, g: 100, b: 100))
        // (77 + 150 + 29) * 100 >> 8 == 100
        XCTAssertTrue(sig.luma.allSatisfy { $0 == 100 })
        XCTAssertEqual(sig.hash, 0)
    }

    func testChangedTilesMatchChangeLocation() {
        let base = engine.signature(of: gradient(1280, 800))
        var changed = gradient(1280, 800)
        // Bottom-right tile (row 7, col 7) only.
        changed.fill(Rect(x: 1180, y: 720, width: 80, height: 60), r: 0, g: 0, b: 0)
        let d = engine.diff(current: changed, previous: base)
        XCTAssertEqual(d.changedTiles, [63])
        XCTAssertEqual(d.changedTiles, d.changedTiles.sorted())
    }

    func testDiff1280x800IsUnder2ms() {
        let a = gradient(1280, 800)
        var b = gradient(1280, 800)
        b.fill(Rect(x: 600, y: 300, width: 120, height: 80), r: 0, g: 0, b: 0)
        let prev = engine.signature(of: a)
        _ = engine.diff(current: b, previous: prev)   // warm-up
        let clock = ContinuousClock()
        var best = Duration.seconds(1)
        for _ in 0..<20 {
            let t = clock.now
            let d = engine.diff(current: b, previous: prev)
            best = min(best, clock.now - t)
            XCTAssertFalse(d.changedTiles.isEmpty)
        }
        let ms = Double(best.components.attoseconds) / 1e15 + Double(best.components.seconds) * 1000
        #if DEBUG
        // Unoptimised test builds: bound loosely; the release (-O) target is <2ms.
        XCTAssertLessThan(ms, 20, "diff took \(ms)ms")
        #else
        XCTAssertLessThan(ms, 2, "diff took \(ms)ms")
        #endif
    }

    func testSignatureIsDeterministic() {
        XCTAssertEqual(engine.signature(of: gradient()), engine.signature(of: gradient()))
        let black = engine.signature(of: PixelBuffer(width: 800, height: 600, r: 0, g: 0, b: 0))
        XCTAssertNotEqual(engine.signature(of: gradient()).luma, black.luma)
    }
}

final class MaskerTests: XCTestCase {
    func testMasksAreBlackInsideAndUntouchedOutside() {
        let src = PixelBuffer(width: 200, height: 100, r: 200, g: 100, b: 50)
        let masker = PrivacyFrameMasker()
        let mask = Rect(x: 20, y: 10, width: 50, height: 30)
        let out = masker.masked(src, rects: [mask, Rect(x: 190, y: 90, width: 100, height: 100)])   // second is clamped
        for y in 0..<100 { for x in 0..<200 {
            let p = out.pixel(x: x, y: y)
            let inA = x >= 20 && x < 70 && y >= 10 && y < 40
            let inB = x >= 190 && y >= 90
            if inA || inB { XCTAssertTrue(p.r == 0 && p.g == 0 && p.b == 0, "(\(x),\(y)) not black") }
            else { XCTAssertTrue(p.r == 200 && p.g == 100 && p.b == 50, "(\(x),\(y)) altered") }
        } }
        XCTAssertEqual(src.pixel(x: 30, y: 20).r, 200, "input must be untouched")
    }

    func testDownscaleCapsMaxDimension() throws {
        let masker = PrivacyFrameMasker(maxDimension: 1280)
        let f = try masker.encode(PixelBuffer(width: 3000, height: 1500, r: 10, g: 200, b: 90))
        XCTAssertEqual(f.width, 1280)
        XCTAssertEqual(f.height, 640)
        let small = try masker.encode(PixelBuffer(width: 400, height: 300, r: 1, g: 2, b: 3))
        XCTAssertEqual(small.width, 400)
        XCTAssertEqual(small.height, 300)
    }

    func testWithinCapEncodesAtSourceSizeAndLeavesInputIntact() throws {
        let masker = PrivacyFrameMasker(maxDimension: 1280)
        let buf = PixelBuffer(width: 1280, height: 800, r: 10, g: 20, b: 30)
        let f = try masker.encode(buf)
        XCTAssertEqual(f.width, 1280)
        XCTAssertEqual(f.height, 800)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(f.jpegData as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(img.width, 1280)
        XCTAssertEqual(buf.pixel(x: 5, y: 5).r, 10)
    }

    func testCaptureTargetSizeCapsLongEdgeAndKeepsAspect() {
        let five = ScreenCaptureProvider.targetSize(pointWidth: 2560, pointHeight: 1440, maxDimension: 1280)
        XCTAssertEqual(five.width, 1280)
        XCTAssertEqual(five.height, 720)
        let tall = ScreenCaptureProvider.targetSize(pointWidth: 900, pointHeight: 1800, maxDimension: 1280)
        XCTAssertEqual(tall.width, 640)
        XCTAssertEqual(tall.height, 1280)
        let small = ScreenCaptureProvider.targetSize(pointWidth: 400, pointHeight: 300, maxDimension: 1280)
        XCTAssertEqual(small.width, 400)
        XCTAssertEqual(small.height, 300)
        let tiny = ScreenCaptureProvider.targetSize(pointWidth: 0, pointHeight: 0, maxDimension: 1280)
        XCTAssertEqual(tiny.width, 1)
        XCTAssertEqual(tiny.height, 1)
    }

    func testJPEGIsValidAndDecodable() throws {
        let f = try PrivacyFrameMasker(maxDimension: 300, jpegQuality: 0.5).encode(PixelBuffer(width: 900, height: 600, r: 50, g: 50, b: 50))
        XCTAssertEqual(Array(f.jpegData.prefix(3)), [0xFF, 0xD8, 0xFF])
        XCTAssertEqual(Array(f.jpegData.suffix(2)), [0xFF, 0xD9])
        let src = try XCTUnwrap(CGImageSourceCreateWithData(f.jpegData as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(img.width, 300)
        XCTAssertEqual(img.height, 200)
    }

    func testConsumeMasksEncodesAndZeroes() throws {
        var buf = PixelBuffer(width: 100, height: 100, r: 255, g: 255, b: 255)
        let f = try PrivacyFrameMasker().consume(&buf, masks: [Rect(x: 0, y: 0, width: 50, height: 50)])
        XCTAssertEqual(Array(f.jpegData.prefix(2)), [0xFF, 0xD8])
        XCTAssertTrue(buf.isZeroed)
        XCTAssertEqual(buf.bytes.count, 100 * 100 * 4)
    }

    func testMaskedRegionSurvivesEncoding() throws {
        var buf = PixelBuffer(width: 100, height: 100, r: 255, g: 255, b: 255)
        let f = try PrivacyFrameMasker(jpegQuality: 0.9).consume(&buf, masks: [Rect(x: 0, y: 0, width: 100, height: 100)])
        let src = try XCTUnwrap(CGImageSourceCreateWithData(f.jpegData as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var one = [UInt8](repeating: 255, count: 4)
        one.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertLessThan(Int(one[0]), 8)
    }

    func testCropAndZero() {
        var b = PixelBuffer(width: 10, height: 10, r: 5, g: 5, b: 5)
        b.fill(Rect(x: 2, y: 2, width: 2, height: 2), r: 9, g: 9, b: 9)
        let c = b.cropped(to: Rect(x: 2, y: 2, width: 4, height: 4))
        XCTAssertEqual(c?.width, 4)
        XCTAssertEqual(c?.pixel(x: 0, y: 0).r, 9)
        XCTAssertEqual(c?.pixel(x: 3, y: 3).r, 5)
        XCTAssertNil(b.cropped(to: Rect(x: 50, y: 50, width: 5, height: 5)))
        b.zero()
        XCTAssertTrue(b.isZeroed)
    }
}
