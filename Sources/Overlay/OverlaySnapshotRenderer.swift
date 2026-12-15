import AppKit
import SwiftUI
import FreefallCore

public enum OverlayRenderError: Error, Sendable, Equatable {
    case invalidSize
    case renderingFailed
    case writeFailed
}

/// Renders `OverlayView` offscreen to PNG data, with an optional backdrop
/// color so snapshots are viewable on their own.
@MainActor
public enum OverlaySnapshotRenderer {
    public static func pngData(
        items: [OverlayItem],
        pixelSize: Size,
        screenFrame: Rect? = nil,
        backdropColor: Color? = nil
    ) throws -> Data {
        guard pixelSize.width > 0, pixelSize.height > 0 else {
            throw OverlayRenderError.invalidSize
        }
        let frame = screenFrame ?? Rect(x: 0, y: 0, width: pixelSize.width, height: pixelSize.height)
        let content = snapshotContent(items: items, screenFrame: frame, pixelSize: pixelSize, backdropColor: backdropColor)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        if let image = renderer.nsImage, let data = pngData(from: image, pixelSize: pixelSize) {
            return data
        }
        return try bitmapData(view: content, pixelSize: pixelSize)
    }

    public static func writePNG(
        items: [OverlayItem],
        pixelSize: Size,
        screenFrame: Rect? = nil,
        backdropColor: Color? = nil,
        to url: URL
    ) throws {
        let data = try pngData(
            items: items,
            pixelSize: pixelSize,
            screenFrame: screenFrame,
            backdropColor: backdropColor
        )
        do {
            try data.write(to: url)
        } catch {
            throw OverlayRenderError.writeFailed
        }
    }

    private static func snapshotContent(
        items: [OverlayItem],
        screenFrame: Rect,
        pixelSize: Size,
        backdropColor: Color?
    ) -> some View {
        ZStack {
            if let backdropColor {
                Rectangle().fill(backdropColor)
            }
            OverlayView(items: items, screenFrame: screenFrame)
        }
        .frame(width: pixelSize.width, height: pixelSize.height)
    }

    /// Rasterizes a rendered `NSImage` into a PNG with exactly the requested
    /// pixel dimensions.
    private static func pngData(from image: NSImage, pixelSize: Size) -> Data? {
        let width = Int(pixelSize.width.rounded())
        let height = Int(pixelSize.height.rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        NSGraphicsContext.current = nil
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// Bitmap fallback when `ImageRenderer` cannot produce output (e.g. no
    /// window-server-backed render path available).
    private static func bitmapData(view: some View, pixelSize: Size) throws -> Data {
        let width = Int(pixelSize.width.rounded())
        let height = Int(pixelSize.height.rounded())
        guard width > 0, height > 0 else { throw OverlayRenderError.invalidSize }

        let hosting = NSHostingView(rootView: AnyView(view))
        hosting.frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw OverlayRenderError.renderingFailed
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw OverlayRenderError.renderingFailed
        }
        return data
    }
}
