import Foundation
import CoreGraphics
import ImageIO
import FreefallCore

/// A masked, downscaled, JPEG-encoded frame. Safe to leave the process boundary.
public struct MaskedFrame: Sendable, Equatable {
    public let jpegData: Data
    public let width: Int
    public let height: Int
    public init(jpegData: Data, width: Int, height: Int) {
        self.jpegData = jpegData; self.width = width; self.height = height
    }
}

/// Blacks out sensitive regions, downscales, and JPEG-encodes entirely in RAM.
public struct PrivacyFrameMasker: Sendable {
    public var maxDimension: Int
    /// 0...1 JPEG quality.
    public var jpegQuality: Double

    public init(maxDimension: Int = 1280, jpegQuality: Double = 0.7) {
        self.maxDimension = max(1, maxDimension); self.jpegQuality = min(1, max(0.01, jpegQuality))
    }

    /// Fills each mask (pixel coordinates, clamped to the frame) with solid black, in place.
    public func applyMasks(_ rects: [Rect], to buffer: inout PixelBuffer) {
        for r in rects { buffer.fill(r, r: 0, g: 0, b: 0) }
    }

    /// Pre-JPEG masked copy; the input is untouched.
    public func masked(_ buffer: PixelBuffer, rects: [Rect]) -> PixelBuffer {
        var copy = buffer
        applyMasks(rects, to: &copy)
        return copy
    }

    /// Output size after capping the larger side at `maxDimension` (never upscales).
    public func scaledSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > maxDimension, longest > 0 else { return (width, height) }
        let f = Double(maxDimension) / Double(longest)
        return (max(1, Int((Double(width) * f).rounded())), max(1, Int((Double(height) * f).rounded())))
    }

    /// Masks, downscales, encodes, then ZEROES `buffer`. Use this for live frames.
    public func consume(_ buffer: inout PixelBuffer, masks: [Rect]) throws -> MaskedFrame {
        defer { buffer.zero() }
        applyMasks(masks, to: &buffer)
        return try encode(buffer)
    }

    /// Downscale + JPEG-encode without modifying `buffer`. Intermediate buffers are zeroed.
    public func encode(_ buffer: PixelBuffer) throws -> MaskedFrame {
        guard !buffer.isEmpty else { throw PerceptionError.invalidBuffer }
        // Fast path: already within the cap (the normal case now that capture is sized at the source), so encode
        // the zero-copy CGImage directly with no CoreGraphics redraw and no intermediate buffer.
        if buffer.width <= maxDimension && buffer.height <= maxDimension {
            let jpeg = try buffer.withCGImage { try Self.jpeg($0, quality: jpegQuality) }
            return MaskedFrame(jpegData: jpeg, width: buffer.width, height: buffer.height)
        }
        let (tw, th) = scaledSize(width: buffer.width, height: buffer.height)
        var scaled = [UInt8](repeating: 0, count: tw * th * 4)
        let jpeg: Data = try buffer.withCGImage { source in
            let image: CGImage? = scaled.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(data: raw.baseAddress, width: tw, height: th, bitsPerComponent: 8,
                                          bytesPerRow: tw * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
                ctx.interpolationQuality = .high
                ctx.draw(source, in: CGRect(x: 0, y: 0, width: tw, height: th))
                return ctx.makeImage()
            }
            guard let image else { throw PerceptionError.encodingFailed("downscale context") }
            return try Self.jpeg(image, quality: jpegQuality)
        }
        scaled.withUnsafeMutableBytes { raw in
            if let b = raw.baseAddress, raw.count > 0 { _ = memset_s(b, raw.count, 0, raw.count) }
        }
        return MaskedFrame(jpegData: jpeg, width: tw, height: th)
    }

    private static func jpeg(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            throw PerceptionError.encodingFailed("no JPEG destination")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw PerceptionError.encodingFailed("finalize") }
        return data as Data
    }
}
