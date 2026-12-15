import Foundation
import FreefallCore

/// Compact, non-reversible fingerprint of a frame: a 64x64 luma thumbnail plus a 64-bit dHash.
/// Kept between observations instead of raw pixels (raw frames are never retained).
public struct FrameSignature: Sendable, Equatable {
    public static let side = 64
    public let sourceWidth: Int
    public let sourceHeight: Int
    public let luma: [UInt8]
    public let hash: UInt64
}

public struct DiffResult: Sendable, Equatable {
    /// Fraction of the 8x8 tiles that changed (0...1).
    public var changedRatio: Double
    /// Changed tile indices, row * 8 + column.
    public var changedTiles: [Int]
    /// Padded bounding box of the change in pixel coordinates of the current frame; nil when nothing changed
    /// (or when there was no comparable previous frame).
    public var cropRect: Rect?
    /// Hamming distance between the two 8x8 dHashes (0...64).
    public var hashDistance: Int
    /// True when there was no comparable previous frame (first frame or size change).
    public var isFirstFrame: Bool
    public var signature: FrameSignature
}

public enum ImageAttachDecision: Sendable, Equatable {
    case skip
    case crop(Rect)
    case full
}

public struct PerceptualDiffEngine: Sendable {
    /// Per-thumbnail-pixel luma change counted as a difference (0...255).
    public var pixelThreshold: Int
    /// Changed-tile ratio at or above which a full frame is sent instead of a crop.
    public var fullFrameRatio: Double
    /// Crop covering at least this fraction of the frame is sent as a full frame.
    public var fullFrameAreaRatio: Double

    public init(pixelThreshold: Int = 16, fullFrameRatio: Double = 0.5, fullFrameAreaRatio: Double = 0.6) {
        self.pixelThreshold = pixelThreshold; self.fullFrameRatio = fullFrameRatio; self.fullFrameAreaRatio = fullFrameAreaRatio
    }

    /// Samples per thumbnail cell along each axis (4x4 strided grid = 16 reads per cell).
    static let samplesPerAxis = 4

    public func signature(of frame: PixelBuffer) -> FrameSignature {
        let side = FrameSignature.side
        var thumb = [UInt8](repeating: 0, count: side * side)
        let w = frame.width, h = frame.height
        if w > 0, h > 0 {
            // Precompute the sampled source columns/rows for every cell once: 4 strided samples per axis.
            let k = Self.samplesPerAxis
            var xOffsets = [Int](repeating: 0, count: side * k)   // byte offsets within a row
            var yOffsets = [Int](repeating: 0, count: side * k)   // byte offsets of rows
            for t in 0..<side {
                let x0 = t * w / side, x1 = max(x0 + 1, min(w, (t + 1) * w / side))
                let y0 = t * h / side, y1 = max(y0 + 1, min(h, (t + 1) * h / side))
                for i in 0..<k {
                    xOffsets[t * k + i] = min(w - 1, x0 + i * (x1 - x0) / k) * 4
                    yOffsets[t * k + i] = min(h - 1, y0 + i * (y1 - y0) / k) * w * 4
                }
            }
            let n = k * k
            frame.bytes.withUnsafeBufferPointer { pxBuf in
                thumb.withUnsafeMutableBufferPointer { out in
                    xOffsets.withUnsafeBufferPointer { xo in
                        yOffsets.withUnsafeBufferPointer { yo in
                            guard let px = pxBuf.baseAddress, let xs = xo.baseAddress, let ys = yo.baseAddress,
                                  let dst = out.baseAddress else { return }
                            for ty in 0..<side {
                                let rowBase = ys + ty * k
                                for tx in 0..<side {
                                    let colBase = xs + tx * k
                                    var sum = 0
                                    for j in 0..<k {
                                        let row = px + rowBase[j]
                                        for i in 0..<k {
                                            let p = row + colBase[i]
                                            sum &+= (77 &* Int(p[0]) &+ 150 &* Int(p[1]) &+ 29 &* Int(p[2])) &>> 8
                                        }
                                    }
                                    dst[ty * side + tx] = UInt8(truncatingIfNeeded: sum / n)
                                }
                            }
                        }
                    }
                }
            }
        }
        return FrameSignature(sourceWidth: w, sourceHeight: h, luma: thumb, hash: Self.dHash(thumb))
    }

    /// 8x8 dHash from a 9-column x 8-row averaged grid of the thumbnail.
    static func dHash(_ thumb: [UInt8]) -> UInt64 {
        let side = FrameSignature.side
        var hash: UInt64 = 0
        thumb.withUnsafeBufferPointer { t in
            guard let base = t.baseAddress, t.count >= side * side else { return }
            var cols = (0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &cols) { raw in
                let c = raw.bindMemory(to: Int.self)
                for cy in 0..<8 {
                    for cx in 0..<9 {
                        let x0 = cx * side / 9, x1 = max(x0 + 1, (cx + 1) * side / 9)
                        var sum = 0
                        for y in (cy * 8)..<(cy * 8 + 8) {
                            let row = base + y * side
                            for x in x0..<x1 { sum &+= Int(row[x]) }
                        }
                        c[cx] = sum / (8 * (x1 - x0))
                    }
                    for cx in 0..<8 where c[cx] > c[cx + 1] { hash |= 1 << UInt64(cy * 8 + cx) }
                }
            }
        }
        return hash
    }

    public func diff(current frame: PixelBuffer, previous: FrameSignature?) -> DiffResult {
        let sig = signature(of: frame)
        guard let prev = previous, prev.sourceWidth == sig.sourceWidth, prev.sourceHeight == sig.sourceHeight,
              prev.luma.count == sig.luma.count else {
            return DiffResult(changedRatio: 1, changedTiles: Array(0..<64), cropRect: nil,
                              hashDistance: previous.map { ($0.hash ^ sig.hash).nonzeroBitCount } ?? 64,
                              isFirstFrame: true, signature: sig)
        }
        let side = FrameSignature.side
        let threshold = pixelThreshold
        var tileMask: UInt64 = 0
        var minX = side, minY = side, maxX = -1, maxY = -1
        sig.luma.withUnsafeBufferPointer { cur in
            prev.luma.withUnsafeBufferPointer { old in
                for y in 0..<side {
                    let rowOff = y * side
                    var rowMin = side, rowMax = -1
                    for x in 0..<side {
                        let d = Int(cur[rowOff + x]) - Int(old[rowOff + x])
                        if d > threshold || d < -threshold {
                            tileMask |= 1 << UInt64((y >> 3) * 8 + (x >> 3))
                            if x < rowMin { rowMin = x }
                            rowMax = x
                        }
                    }
                    if rowMax >= 0 {
                        minX = min(minX, rowMin); maxX = max(maxX, rowMax)
                        minY = min(minY, y); maxY = y
                    }
                }
            }
        }
        var sorted: [Int] = []
        sorted.reserveCapacity(tileMask.nonzeroBitCount)
        var m = tileMask
        while m != 0 { sorted.append(m.trailingZeroBitCount); m &= m - 1 }
        var crop: Rect?
        if maxX >= 0 {
            // Thumbnail pixel -> source pixels, padded by two thumbnail pixels to keep surrounding context.
            let sx = Double(sig.sourceWidth) / Double(side), sy = Double(sig.sourceHeight) / Double(side)
            let x0 = max(0, Double(minX - 2) * sx), y0 = max(0, Double(minY - 2) * sy)
            let x1 = min(Double(sig.sourceWidth), Double(maxX + 3) * sx), y1 = min(Double(sig.sourceHeight), Double(maxY + 3) * sy)
            crop = Rect(x: x0.rounded(.down), y: y0.rounded(.down), width: (x1 - x0).rounded(.up), height: (y1 - y0).rounded(.up))
        }
        return DiffResult(changedRatio: Double(sorted.count) / 64, changedTiles: sorted, cropRect: crop,
                          hashDistance: (prev.hash ^ sig.hash).nonzeroBitCount, isFirstFrame: false, signature: sig)
    }

    /// SPEC 4.1 policy. `diff == nil` means no frame has been compared.
    ///  - AX rich and unchanged -> skip the image entirely.
    ///  - nothing visibly changed since the last frame -> skip.
    ///  - small change -> crop to the changed region; large change / no baseline -> full frame.
    /// (The canvas/opaque fallback, interactiveCount < 5, is decided by the pipeline before this is consulted.)
    public func shouldAttachImage(axRich: Bool, axUnchanged: Bool, diff: DiffResult?) -> ImageAttachDecision {
        if axRich && axUnchanged { return .skip }
        guard let diff else { return .full }
        if diff.isFirstFrame { return .full }
        if diff.changedTiles.isEmpty { return .skip }
        guard let crop = diff.cropRect, diff.changedRatio < fullFrameRatio else { return .full }
        let frameArea = Double(diff.signature.sourceWidth * diff.signature.sourceHeight)
        if frameArea > 0, crop.width * crop.height / frameArea >= fullFrameAreaRatio { return .full }
        return .crop(crop)
    }
}
