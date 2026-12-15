import Foundation
import CoreGraphics
import ScreenCaptureKit
import FreefallCore

public enum WindowTarget: Sendable, Equatable {
    case pid(Int32)
    case windowID(UInt32)
}

/// A captured frame: pixels plus where it sits on screen.
public struct CapturedFrame: Sendable {
    public var pixels: PixelBuffer
    /// Screen rectangle (CG global, top-left origin, points) the pixels cover.
    public var frame: Rect
    public init(pixels: PixelBuffer, frame: Rect) { self.pixels = pixels; self.frame = frame }
    /// Pixels per screen point.
    public var scale: Double { frame.width > 0 ? Double(pixels.width) / frame.width : 1 }
}

public protocol FrameCapturing: Sendable {
    func captureDisplay() async throws -> CapturedFrame
    func captureWindow(_ target: WindowTarget) async throws -> CapturedFrame
}

/// ScreenCaptureKit-backed capture. CGImage is converted to a `PixelBuffer` inside this type; no CGImage crosses actors.
/// ScreenCaptureKit scales on the GPU straight to the output size (long edge capped at `maxDimension`, aspect preserved),
/// so a 5K Retina window never materialises as a full-resolution CPU buffer. `CapturedFrame.scale` (pixels per point)
/// maps pixel coordinates back to global screen points.
public struct ScreenCaptureProvider: FrameCapturing {
    /// Long-edge cap of captured frames, in pixels.
    public var maxDimension: Int

    public init(maxDimension: Int = 1280) { self.maxDimension = max(1, maxDimension) }

    /// True when Screen Recording permission is reported granted (does not prompt).
    /// Note: macOS caches this per process and it can stay false after a grant; capture does not rely on it.
    public static func preflight() -> Bool { CGPreflightScreenCaptureAccess() }

    /// Output pixel size for a `pointWidth` x `pointHeight` source: long edge capped at `maxDimension`,
    /// aspect ratio preserved, never upscaled past 1 pixel per point, never below 1x1.
    public static func targetSize(pointWidth: Double, pointHeight: Double, maxDimension: Int) -> (width: Int, height: Int) {
        let w = max(1, pointWidth), h = max(1, pointHeight)
        let longest = max(w, h)
        let f = min(1, Double(max(1, maxDimension)) / longest)
        return (max(1, Int((w * f).rounded())), max(1, Int((h * f).rounded())))
    }

    public func captureDisplay() async throws -> CapturedFrame {
        let content = try await Self.shareableContent()
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw PerceptionError.captureFailed("no display")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let frame = Rect(x: Double(display.frame.origin.x), y: Double(display.frame.origin.y),
                         width: Double(display.frame.width), height: Double(display.frame.height))
        return try await grab(filter: filter, frame: frame)
    }

    public func captureWindow(_ target: WindowTarget) async throws -> CapturedFrame {
        let content = try await Self.shareableContent()
        let candidates = content.windows.filter { w in
            guard w.isOnScreen, w.windowLayer == 0, w.frame.width > 1, w.frame.height > 1 else { return false }
            switch target {
            case .windowID(let id): return w.windowID == id
            case .pid(let pid): return w.owningApplication?.processID == pid
            }
        }
        guard let window = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
            throw PerceptionError.noWindow
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let frame = Rect(x: Double(window.frame.origin.x), y: Double(window.frame.origin.y),
                         width: Double(window.frame.width), height: Double(window.frame.height))
        return try await grab(filter: filter, frame: frame)
    }

    /// Asks ScreenCaptureKit directly instead of trusting the (per-process cached, often stale) preflight.
    /// Only reports `screenRecordingDenied` when SCK fails AND preflight agrees access is missing.
    private static func shareableContent() async throws -> SCShareableContent {
        do { return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch {
            if !preflight() { throw PerceptionError.screenRecordingDenied }
            throw PerceptionError.captureFailed("shareable content: \(error.localizedDescription)")
        }
    }

    private func grab(filter: SCContentFilter, frame: Rect) async throws -> CapturedFrame {
        let size = Self.targetSize(pointWidth: frame.width, pointHeight: frame.height, maxDimension: maxDimension)
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        let image: CGImage
        do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
        catch { throw PerceptionError.captureFailed("screenshot: \(error.localizedDescription)") }
        return CapturedFrame(pixels: try Self.pixelBuffer(from: image), frame: frame)
    }

    /// Redraws the CGImage into an RGBA bitmap we own, then lets the CGImage go.
    static func pixelBuffer(from image: CGImage) throws -> PixelBuffer {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { throw PerceptionError.invalidBuffer }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw PerceptionError.invalidBuffer }
        return PixelBuffer(width: w, height: h, bytes: bytes)
    }
}
