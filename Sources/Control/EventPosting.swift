import Foundation
import FreefallCore

/// Modifier flags, independent of CoreGraphics so the executor and fakes stay OS-free.
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
    public static let function = KeyModifiers(rawValue: 1 << 4)
    public static let capsLock = KeyModifiers(rawValue: 1 << 5)
}

public enum ButtonAction: String, Sendable, Equatable {
    case down, up
}

/// Synchronous OS event injection. Every event produced by an implementation MUST carry
/// `SyntheticEventTag.value` in `eventSourceUserData`.
public protocol EventPosting: Sendable {
    func moveMouse(to point: Point)
    func mouseButton(_ action: ButtonAction, button: MouseButton, clickState: Int, at point: Point)
    /// A `mouseDragged` event for `button` (button must currently be held).
    func dragMouse(to point: Point, button: MouseButton)
    /// `unicode` non-nil means the event carries that text (CGEventKeyboardSetUnicodeString).
    func keyEvent(keyCode: UInt16, down: Bool, flags: KeyModifiers, unicode: String?)
    func scroll(dx: Double, dy: Double, at point: Point)
}

public struct FrontmostApp: Sendable, Equatable {
    public var name: String
    public var bundleID: String?
    public init(name: String, bundleID: String?) { self.name = name; self.bundleID = bundleID }
}

public protocol AppFocusing: Sendable {
    /// Brings the app to the front, launching it if needed. Returns whether it ended up frontmost.
    func focus(bundleIDOrName: String) async -> Bool
    func frontmostApp() -> FrontmostApp?
}

/// Live accessibility / pointer queries needed at execution time.
public protocol AXElementResolving: Sendable {
    /// Current frame (CG global coordinates) of the element, or nil if it is gone.
    func currentFrame(ofElementID id: String) -> Rect?
    func elementExists(id: String) -> Bool
    func currentMouseLocation() -> Point
}

/// Time source + sleeping, so tests can run with a virtual clock.
public protocol Sleeping: Sendable {
    func sleep(ms: Int) async
    /// Monotonic milliseconds.
    func nowMs() -> Double
}

public struct SystemSleeper: Sleeping {
    public init() {}
    public func sleep(ms: Int) async {
        guard ms > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
    }
    public func nowMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
    }
}
