import Foundation
import CoreGraphics
import FreefallCore

/// Raw RGBA (8 bits per channel, row-major, no padding, top-left origin) pixels held in RAM.
/// Value type: the owner is responsible for calling `zero()` once the pixels are no longer needed.
/// `zero()` only wipes the storage this value uniquely owns; copy-on-write means a second live copy
/// would survive, so the pipeline mutates its single owned variable in place.
public struct PixelBuffer: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var bytes: [UInt8]

    public init(width: Int, height: Int, bytes: [UInt8]) {
        precondition(width >= 0 && height >= 0 && bytes.count == width * height * 4, "PixelBuffer byte count mismatch")
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    /// Solid-colour buffer (alpha 255 unless given).
    public init(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        var i = 0
        while i < data.count { data[i] = r; data[i + 1] = g; data[i + 2] = b; data[i + 3] = a; i += 4 }
        self.init(width: width, height: height, bytes: data)
    }

    public var bytesPerRow: Int { width * 4 }
    public var isEmpty: Bool { width == 0 || height == 0 }

    public func pixel(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let o = (y * width + x) * 4
        return (bytes[o], bytes[o + 1], bytes[o + 2], bytes[o + 3])
    }

    /// Integer pixel bounds of `rect` clamped to the buffer: (x0, y0, x1, y1), half-open. nil when empty.
    func clampedBounds(of rect: Rect) -> (x0: Int, y0: Int, x1: Int, y1: Int)? {
        guard rect.width > 0, rect.height > 0, rect.x.isFinite, rect.y.isFinite else { return nil }
        let x0 = max(0, Int(rect.x.rounded(.down)))
        let y0 = max(0, Int(rect.y.rounded(.down)))
        let x1 = min(width, Int(min(rect.maxX, Double(width)).rounded(.up)))
        let y1 = min(height, Int(min(rect.maxY, Double(height)).rounded(.up)))
        guard x1 > x0, y1 > y0 else { return nil }
        return (x0, y0, x1, y1)
    }

    /// Fills `rect` (pixel coordinates, clamped) with an opaque colour.
    public mutating func fill(_ rect: Rect, r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0) {
        guard let (x0, y0, x1, y1) = clampedBounds(of: rect) else { return }
        let w = width
        bytes.withUnsafeMutableBufferPointer { p in
            for y in y0..<y1 {
                var o = (y * w + x0) * 4
                for _ in x0..<x1 { p[o] = r; p[o + 1] = g; p[o + 2] = b; p[o + 3] = 255; o += 4 }
            }
        }
    }

    /// Returns the sub-buffer covering `rect` (pixel coordinates, clamped), or nil when it is empty.
    public func cropped(to rect: Rect) -> PixelBuffer? {
        guard let (x0, y0, x1, y1) = clampedBounds(of: rect) else { return nil }
        let cw = x1 - x0, ch = y1 - y0
        var out = [UInt8](repeating: 0, count: cw * ch * 4)
        bytes.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for row in 0..<ch {
                    let s = ((y0 + row) * width + x0) * 4
                    let d = row * cw * 4
                    for i in 0..<(cw * 4) { dst[d + i] = src[s + i] }
                }
            }
        }
        return PixelBuffer(width: cw, height: ch, bytes: out)
    }

    /// Securely wipes the pixel bytes in place (not optimised away; `memset_s`).
    public mutating func zero() {
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            _ = memset_s(base, raw.count, 0, raw.count)
        }
    }

    public var isZeroed: Bool { !bytes.contains { $0 != 0 } }

    /// Calls `body` with a zero-copy CGImage over the bytes. The image MUST NOT escape the closure.
    func withCGImage<R>(_ body: (CGImage) throws -> R) throws -> R {
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, !isEmpty,
                  let provider = CGDataProvider(dataInfo: nil, data: base, size: raw.count, releaseData: { _, _, _ in }),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw PerceptionError.invalidBuffer }
            return try body(image)
        }
    }
}
