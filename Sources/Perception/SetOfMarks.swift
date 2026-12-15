import Foundation
import CoreGraphics
import CoreText
import Vision
import FreefallCore

public struct OCRBox: Sendable, Equatable {
    public var text: String
    /// Pixel rect, top-left origin.
    public var rect: Rect
    public var confidence: Float
    public init(text: String, rect: Rect, confidence: Float = 1) {
        self.text = text; self.rect = rect; self.confidence = confidence
    }
}

public struct SoMark: Sendable, Equatable {
    public var id: Int
    public var rect: Rect
    public var text: String
    /// Point to pass to `click_xy` for mark `id`.
    public var center: Point { rect.center }
    public init(id: Int, rect: Rect, text: String) { self.id = id; self.rect = rect; self.text = text }
}

public protocol OCRRecognizing: Sendable {
    func recognize(in frame: PixelBuffer) async throws -> [OCRBox]
}

/// Vision `VNRecognizeTextRequest` (accurate). Text stays in RAM.
public struct VisionOCRRecognizer: OCRRecognizing {
    public var minimumConfidence: Float
    public init(minimumConfidence: Float = 0.3) { self.minimumConfidence = minimumConfidence }

    public func recognize(in frame: PixelBuffer) async throws -> [OCRBox] {
        try recognizeSync(frame)
    }

    func recognizeSync(_ frame: PixelBuffer) throws -> [OCRBox] {
        let w = Double(frame.width), h = Double(frame.height)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        do {
            try frame.withCGImage { image in
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            }
        } catch let e as PerceptionError { throw e }
        catch { throw PerceptionError.ocrFailed(error.localizedDescription) }

        var boxes: [OCRBox] = []
        for obs in request.results ?? [] {
            guard let cand = obs.topCandidates(1).first, cand.confidence >= minimumConfidence else { continue }
            let bb = obs.boundingBox   // normalised, origin bottom-left
            boxes.append(OCRBox(text: cand.string,
                                rect: Rect(x: bb.minX * w, y: (1 - bb.maxY) * h, width: bb.width * w, height: bb.height * h),
                                confidence: cand.confidence))
        }
        return boxes
    }
}

/// Draws numbered tags on OCR boxes (and an optional labelled coordinate grid) so the model can `click_xy` a mark's centre.
public struct SetOfMarksComposer: Sendable {
    public var maxMarks: Int
    public init(maxMarks: Int = 80) { self.maxMarks = maxMarks }

    /// Maps a pixel rect of a `frameWidth` x `frameHeight` image showing `windowFrame` (global macOS points, top-left
    /// origin) to global points. Exact for any pixel density (Retina 2x, downscaled captures, secondary displays).
    public static func globalRect(_ px: Rect, frameWidth: Int, frameHeight: Int, windowFrame: Rect) -> Rect {
        let sx = frameWidth > 0 ? windowFrame.width / Double(frameWidth) : 1
        let sy = frameHeight > 0 ? windowFrame.height / Double(frameHeight) : 1
        return Rect(x: windowFrame.x + px.x * sx, y: windowFrame.y + px.y * sy, width: px.width * sx, height: px.height * sy)
    }

    /// - Parameters:
    ///   - windowFrame: screen rect (global macOS points) the frame shows. When set, returned marks are in global
    ///     points (directly usable with `click_xy`); when nil they stay in frame pixels. Drawing is always in pixels.
    /// - Returns: annotated copy of `frame` (input untouched) and marks numbered 1... in reading order.
    public func compose(frame: PixelBuffer, ocr: [OCRBox], gridStep: Int? = nil,
                        windowFrame: Rect? = nil) -> (annotated: PixelBuffer, marks: [SoMark]) {
        let usable = ocr
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty && $0.rect.width > 0 && $0.rect.height > 0 }
            .sorted { a, b in
                if abs(a.rect.y - b.rect.y) > max(a.rect.height, b.rect.height) * 0.5 { return a.rect.y < b.rect.y }
                return a.rect.x < b.rect.x
            }
            .prefix(maxMarks)
        let marks = usable.enumerated().map { SoMark(id: $0.offset + 1, rect: $0.element.rect, text: $0.element.text) }

        var out = frame
        let w = frame.width, h = frame.height
        guard !frame.isEmpty else { return (out, marks) }
        out.bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            if let step = gridStep, step > 0 { Self.drawGrid(ctx, width: w, height: h, step: step) }
            for m in marks { Self.drawMark(ctx, mark: m, height: h) }
        }
        guard let windowFrame else { return (out, marks) }
        return (out, marks.map {
            SoMark(id: $0.id, rect: Self.globalRect($0.rect, frameWidth: w, frameHeight: h, windowFrame: windowFrame), text: $0.text)
        })
    }

    private static func drawGrid(_ ctx: CGContext, width: Int, height: Int, step: Int) {
        ctx.setStrokeColor(CGColor(red: 1, green: 0, blue: 1, alpha: 0.35))
        ctx.setLineWidth(1)
        var x = step
        while x < width { ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: height)); x += step }
        var y = step
        while y < height { let cy = height - y; ctx.move(to: CGPoint(x: 0, y: cy)); ctx.addLine(to: CGPoint(x: width, y: cy)); y += step }
        ctx.strokePath()
        x = step
        while x < width { drawLabel(ctx, "\(x)", x: Double(x) + 2, topY: 0, height: height, size: 10, fg: (0.6, 0, 0.6), bg: (1, 1, 1)); x += step }
        y = step
        while y < height { drawLabel(ctx, "\(y)", x: 0, topY: Double(y) + 1, height: height, size: 10, fg: (0.6, 0, 0.6), bg: (1, 1, 1)); y += step }
    }

    private static func drawMark(_ ctx: CGContext, mark: SoMark, height: Int) {
        let r = mark.rect
        ctx.setStrokeColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.setLineWidth(2)
        ctx.stroke(CGRect(x: r.x, y: Double(height) - r.maxY, width: r.width, height: r.height))
        let tagTop = r.y - 16 >= 0 ? r.y - 16 : r.y
        drawLabel(ctx, "\(mark.id)", x: r.x, topY: tagTop, height: height, size: 13, fg: (0, 0, 0), bg: (1, 0.9, 0))
    }

    /// Filled tag with text. `topY` is top-left-origin; context is bottom-left-origin.
    private static func drawLabel(_ ctx: CGContext, _ text: String, x: Double, topY: Double, height: Int,
                                  size: CGFloat, fg: (CGFloat, CGFloat, CGFloat), bg: (CGFloat, CGFloat, CGFloat)) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let tw = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let boxH = ascent + descent + 2, boxW = tw + 6
        let cgY = CGFloat(height) - CGFloat(topY) - boxH
        ctx.setFillColor(CGColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 0.92))
        ctx.fill(CGRect(x: x, y: cgY, width: boxW, height: boxH))
        ctx.setFillColor(CGColor(red: fg.0, green: fg.1, blue: fg.2, alpha: 1))
        ctx.textPosition = CGPoint(x: x + 3, y: cgY + descent + 1)
        CTLineDraw(line, ctx)
    }
}
