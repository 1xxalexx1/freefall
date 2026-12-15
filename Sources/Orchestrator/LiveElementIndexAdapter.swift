import CoreGraphics
import Foundation
import FreefallCore
import Perception
import Control

/// Bridges `Perception.LiveElementIndex` to `Control.AXElementResolving` so `InputExecutor`
/// resolves live element frames from the most recent perception pass.
public struct LiveElementIndexAdapter: Control.AXElementResolving, Sendable {
    public let index: Perception.LiveElementIndex
    public let mouseLocationProvider: @Sendable () -> Point

    public init(
        index: Perception.LiveElementIndex,
        mouseLocationProvider: @escaping @Sendable () -> Point = LiveElementIndexAdapter.defaultMouseLocation
    ) {
        self.index = index
        self.mouseLocationProvider = mouseLocationProvider
    }

    public static func defaultMouseLocation() -> Point {
        let loc = CGEvent(source: nil)?.location ?? .zero
        return Point(x: Double(loc.x), y: Double(loc.y))
    }

    public func currentFrame(ofElementID id: String) -> Rect? {
        index.currentFrame(of: id)
    }

    public func elementExists(id: String) -> Bool {
        index.currentFrame(of: id) != nil
    }

    public func currentMouseLocation() -> Point {
        mouseLocationProvider()
    }
}
