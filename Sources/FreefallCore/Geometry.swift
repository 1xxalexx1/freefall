import Foundation

public struct Point: Sendable, Equatable, Hashable, Codable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct Size: Sendable, Equatable, Hashable, Codable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}

public struct Rect: Sendable, Equatable, Hashable, Codable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public init(origin: Point, size: Size) {
        self.init(x: origin.x, y: origin.y, width: size.width, height: size.height)
    }
    public var origin: Point { Point(x: x, y: y) }
    public var size: Size { Size(width: width, height: height) }
    public var center: Point { Point(x: x + width / 2, y: y + height / 2) }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public func contains(_ p: Point) -> Bool { p.x >= x && p.x <= maxX && p.y >= y && p.y <= maxY }
}

/// Converts between the CG/AX global space (origin top-left of the primary display, y grows down)
/// and the AppKit global space (origin bottom-left of the primary display, y grows up).
/// Both spaces span all displays; the flip is always around the primary display height,
/// so displays above or left of the primary get negative (CG) / positive-above (AppKit) values naturally.
public struct CoordinateConverter: Sendable, Equatable {
    public var primaryScreenHeight: Double
    public init(primaryScreenHeight: Double) { self.primaryScreenHeight = primaryScreenHeight }

    public func cgToAppKit(_ p: Point) -> Point { Point(x: p.x, y: primaryScreenHeight - p.y) }
    public func appKitToCG(_ p: Point) -> Point { Point(x: p.x, y: primaryScreenHeight - p.y) }

    public func cgToAppKit(_ r: Rect) -> Rect {
        Rect(x: r.x, y: primaryScreenHeight - r.y - r.height, width: r.width, height: r.height)
    }
    public func appKitToCG(_ r: Rect) -> Rect {
        Rect(x: r.x, y: primaryScreenHeight - r.y - r.height, width: r.width, height: r.height)
    }
}
