import XCTest
import FreefallCore
import Safety
@testable import Perception

struct FakeApp: FrontmostAppProviding {
    var info: FrontmostAppInfo? = FrontmostAppInfo(pid: 42, bundleID: "com.example.app", name: "Example")
    func frontmostApp() -> FrontmostAppInfo? { info }
}

struct FakeAX: AXTreeExtracting {
    var root: AXNodeSnapshot?
    var onExtract: (@Sendable () -> Void)? = nil
    func extract(app: FrontmostAppInfo, limits: AXExtractionLimits) throws -> AXExtraction {
        onExtract?()
        return AXExtraction(app: app, windowTitle: root?.title, windowFrame: root?.frame, root: root, rawNodeCount: 1)
    }
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

struct FakeCapture: FrameCapturing {
    var frame = Rect(x: 100, y: 50, width: 400, height: 300)
    var counter = CallCounter()
    var paint: @Sendable (inout PixelBuffer) -> Void = { _ in }
    func captureDisplay() async throws -> CapturedFrame { try await captureWindow(.pid(0)) }
    func captureWindow(_ target: WindowTarget) async throws -> CapturedFrame {
        counter.bump()
        var b = PixelBuffer(width: Int(frame.width), height: Int(frame.height), r: 240, g: 240, b: 240)
        paint(&b)
        return CapturedFrame(pixels: b, frame: frame)
    }
}

struct FakeOCR: OCRRecognizing {
    var boxes: [OCRBox]
    func recognize(in frame: PixelBuffer) async throws -> [OCRBox] { boxes }
}

final class PipelineTests: XCTestCase {
    let window = Rect(x: 100, y: 50, width: 400, height: 300)
    let policy = RedactionPolicy(blocklist: ["com.1password.1password", "Keychain Access"])

    func richTree(buttons: Int = 8, extra: [AXNodeSnapshot] = []) -> AXNodeSnapshot {
        let kids = (0..<buttons).map { AXNodeSnapshot(role: "AXButton", title: "B\($0)", frame: Rect(x: 110 + Double($0 * 30), y: 60, width: 25, height: 20)) }
        return AXNodeSnapshot(role: "AXWindow", title: "Main", frame: window, children: kids + extra)
    }

    func pipeline(app: FakeApp = FakeApp(), tree: AXNodeSnapshot?, capture: FakeCapture = FakeCapture(),
                  ocr: [OCRBox] = [], blocked: any BlockedRegionProviding = NoBlockedRegions()) -> HybridPerceptionPipeline {
        HybridPerceptionPipeline(appProvider: app, axExtractor: FakeAX(root: tree), capturer: capture, ocr: FakeOCR(boxes: ocr),
                                 blockedRegions: blocked, redaction: policy)
    }

    func testRichAXUnchangedAttachesNoImage() async {
        let cap = FakeCapture()
        let p = pipeline(tree: richTree(), capture: cap)
        let first = await p.observe(mode: .axVision, previous: nil)
        XCTAssertNotNil(first.frame, "first axVision has no baseline -> image")
        XCTAssertFalse(first.usedCanvasFallback)
        let second = await p.observe(mode: .axVision, previous: first.state)
        XCTAssertNil(second.frame)
        XCTAssertEqual(second.imageDecision, .skip)
        XCTAssertEqual(cap.counter.value, 1, "no capture needed when AX is rich and unchanged")
        XCTAssertEqual(second.appName, "Example")
        XCTAssertEqual(second.windowTitle, "Main")
        XCTAssertTrue(second.axText.contains("button"))
        XCTAssertEqual(second.interactiveCount, 8)
    }

    func testAXModeNeverCapturesWhenRich() async {
        let cap = FakeCapture()
        let obs = await pipeline(tree: richTree(), capture: cap).observe(mode: .ax, previous: nil)
        XCTAssertNil(obs.frame)
        XCTAssertEqual(cap.counter.value, 0)
    }

    func testRichAXChangedPixelsCropsToChange() async throws {
        let base = FakeCapture()
        let p1 = pipeline(tree: richTree(), capture: base)
        let first = await p1.observe(mode: .axVision, previous: nil)
        var cap2 = base
        cap2.paint = { $0.fill(Rect(x: 300, y: 200, width: 40, height: 30), r: 0, g: 0, b: 200) }
        let p2 = pipeline(tree: richTree(extra: [AXNodeSnapshot(role: "AXStaticText", value: "changed", frame: Rect(x: 120, y: 100, width: 50, height: 10))]), capture: cap2)
        let second = await p2.observe(mode: .axVision, previous: first.state)
        guard case .crop = second.imageDecision else { return XCTFail("expected crop, got \(second.imageDecision)") }
        let f = try XCTUnwrap(second.frame)
        XCTAssertLessThan(f.width, 400)
        let region = try XCTUnwrap(second.imageRegion)
        XCTAssertTrue(region.contains(Point(x: 100 + 310, y: 50 + 215)), "region \(region) should cover the change in screen space")
    }

    func testOpaqueCanvasAttachesFrameAndMarks() async throws {
        let tree = AXNodeSnapshot(role: "AXWindow", title: "Canvas", frame: window,
                                  children: [AXNodeSnapshot(role: "AXButton", title: "Only", frame: Rect(x: 110, y: 60, width: 20, height: 20))])
        let boxes = [OCRBox(text: "Export", rect: Rect(x: 40, y: 30, width: 80, height: 20)),
                     OCRBox(text: "Share", rect: Rect(x: 200, y: 100, width: 60, height: 20))]
        let obs = await pipeline(tree: tree, ocr: boxes).observe(mode: .ax, previous: nil)
        XCTAssertTrue(obs.usedCanvasFallback)
        XCTAssertLessThan(obs.interactiveCount, 5)
        let f = try XCTUnwrap(obs.frame)
        XCTAssertEqual(Array(f.jpegData.prefix(2)), [0xFF, 0xD8])
        XCTAssertEqual(obs.marks.map(\.text), ["Export", "Share"])
        // Marks are in SCREEN coordinates: window origin (100,50) + box centre (80,40).
        XCTAssertEqual(obs.marks[0].center, Point(x: 180, y: 90))
        XCTAssertEqual(obs.imageRegion, window)
    }

    func testAXTextStartsWithCoordinateSpaceHeader() async {
        let obs = await pipeline(tree: richTree()).observe(mode: .ax, previous: nil)
        let first = obs.axText.split(separator: "\n").first.map(String.init)
        XCTAssertEqual(first, "# coords: window=(100,50,400,300) in global macOS points; click_xy and element frames use these points")
    }

    func testRetinaCaptureMarksAreGlobalPoints() async throws {
        // Capturer returns 2 pixels per point (800x600 px for the 400x300 pt window).
        struct RetinaCapture: FrameCapturing {
            let window: Rect
            func captureDisplay() async throws -> CapturedFrame { try await captureWindow(.pid(0)) }
            func captureWindow(_ target: WindowTarget) async throws -> CapturedFrame {
                CapturedFrame(pixels: PixelBuffer(width: Int(window.width) * 2, height: Int(window.height) * 2, r: 240, g: 240, b: 240),
                              frame: window)
            }
        }
        let tree = AXNodeSnapshot(role: "AXWindow", title: "Canvas", frame: window, children: [])
        let boxes = [OCRBox(text: "Export", rect: Rect(x: 80, y: 60, width: 160, height: 40))]
        let p = HybridPerceptionPipeline(appProvider: FakeApp(), axExtractor: FakeAX(root: tree), capturer: RetinaCapture(window: window),
                                         ocr: FakeOCR(boxes: boxes), redaction: policy)
        let obs = await p.observe(mode: .ax, previous: nil)
        XCTAssertEqual(obs.marks.first?.center, Point(x: 180, y: 90))
        XCTAssertEqual(obs.imageRegion, window)
    }

    func testBlocklistedAppIsRedactedWithNoAXAndNoFrame() async {
        let cap = FakeCapture()
        let ax = CallCounter()
        let p = HybridPerceptionPipeline(
            appProvider: FakeApp(info: FrontmostAppInfo(pid: 7, bundleID: "com.1password.1password", name: "1Password")),
            axExtractor: FakeAX(root: richTree(), onExtract: { ax.bump() }), capturer: cap, ocr: FakeOCR(boxes: []), redaction: policy)
        let obs = await p.observe(mode: .windowVision, previous: nil)
        XCTAssertTrue(obs.redacted)
        XCTAssertNil(obs.frame)
        XCTAssertEqual(obs.axText, "")
        XCTAssertTrue(obs.marks.isEmpty)
        XCTAssertNil(obs.windowTitle)
        XCTAssertEqual(obs.appName, "1Password")
        XCTAssertEqual(ax.value, 0, "AX must not even be queried")
        XCTAssertEqual(cap.counter.value, 0)
    }

    func testBlocklistedByNameSubstring() async {
        let p = pipeline(app: FakeApp(info: FrontmostAppInfo(pid: 7, bundleID: nil, name: "Keychain Access")), tree: richTree())
        let obs = await p.observe(mode: .ax, previous: nil)
        XCTAssertTrue(obs.redacted)
    }

    func testBuffersAreZeroedAndSecureFieldsMasked() async throws {
        let secure = AXNodeSnapshot(role: "AXTextField", subrole: "AXSecureTextField", title: "Password", value: "hunter2",
                                    frame: Rect(x: 150, y: 100, width: 100, height: 30))
        var cap = FakeCapture()
        cap.paint = { $0.fill(Rect(x: 0, y: 0, width: 400, height: 300), r: 255, g: 255, b: 255) }
        let p = pipeline(tree: richTree(extra: [secure]), capture: cap)
        let obs = await p.observe(mode: .windowVision, previous: nil)
        XCTAssertNotNil(obs.frame)
        XCTAssertGreaterThanOrEqual(obs.metrics.buffersZeroed, 1)
        XCTAssertEqual(obs.metrics.residualNonZeroBytes, 0)
        XCTAssertFalse(obs.axText.contains("hunter2"))
        XCTAssertTrue(obs.axText.contains("secure field"))
    }

    func testCanvasBuffersZeroedIncludingDerived() async {
        let tree = AXNodeSnapshot(role: "AXWindow", title: "Canvas", frame: window)
        let obs = await pipeline(tree: tree, ocr: [OCRBox(text: "Hi", rect: Rect(x: 5, y: 5, width: 30, height: 10))]).observe(mode: .ax, previous: nil)
        XCTAssertNotNil(obs.frame)
        XCTAssertEqual(obs.metrics.residualNonZeroBytes, 0)
        XCTAssertGreaterThanOrEqual(obs.metrics.buffersZeroed, 2)
    }

    func testBlockedRegionsAreMaskedInTheFrame() async throws {
        struct Region: BlockedRegionProviding {
            func blockedRegions(policy: RedactionPolicy) -> [Rect] { [Rect(x: 100, y: 50, width: 400, height: 300)] }
        }
        let p = pipeline(tree: richTree(), blocked: Region())
        let obs = await p.observe(mode: .windowVision, previous: nil)
        let jpeg = try XCTUnwrap(obs.frame).jpegData
        let src = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var px = [UInt8](repeating: 255, count: 4)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertLessThan(Int(px[0]), 10)
    }

    func testNoFrontmostApp() async {
        let obs = await pipeline(app: FakeApp(info: nil), tree: nil).observe(mode: .ax, previous: nil)
        XCTAssertNil(obs.appName)
        XCTAssertFalse(obs.warnings.isEmpty)
    }
}
import ImageIO
