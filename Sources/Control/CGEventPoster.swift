import CoreGraphics
import FreefallCore

/// Real `EventPosting`. Every event is stamped with `SyntheticEventTag.value`.
/// The `make…` builders are exposed so tests can verify tagging without posting.
public struct CGEventPoster: EventPosting {
    public init() {}

    private static func source() -> CGEventSource? { CGEventSource(stateID: .combinedSessionState) }

    private static func tag(_ event: CGEvent?) -> CGEvent? {
        event?.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.value)
        return event
    }

    private static func cgPoint(_ p: Point) -> CGPoint { CGPoint(x: p.x, y: p.y) }

    private static func cgButton(_ b: MouseButton) -> CGMouseButton {
        switch b { case .left: .left; case .right: .right; case .middle: .center }
    }

    public static func makeMoveEvent(to p: Point) -> CGEvent? {
        tag(CGEvent(mouseEventSource: source(), mouseType: .mouseMoved, mouseCursorPosition: cgPoint(p), mouseButton: .left))
    }

    public static func makeButtonEvent(_ action: ButtonAction, button: MouseButton, clickState: Int, at p: Point) -> CGEvent? {
        let type: CGEventType
        switch (button, action) {
        case (.left, .down): type = .leftMouseDown
        case (.left, .up): type = .leftMouseUp
        case (.right, .down): type = .rightMouseDown
        case (.right, .up): type = .rightMouseUp
        case (.middle, .down): type = .otherMouseDown
        case (.middle, .up): type = .otherMouseUp
        }
        let e = CGEvent(mouseEventSource: source(), mouseType: type, mouseCursorPosition: cgPoint(p), mouseButton: cgButton(button))
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickState)))
        return tag(e)
    }

    public static func makeDragEvent(to p: Point, button: MouseButton) -> CGEvent? {
        let type: CGEventType
        switch button {
        case .left: type = .leftMouseDragged
        case .right: type = .rightMouseDragged
        case .middle: type = .otherMouseDragged
        }
        return tag(CGEvent(mouseEventSource: source(), mouseType: type, mouseCursorPosition: cgPoint(p), mouseButton: cgButton(button)))
    }

    public static func cgFlags(_ m: KeyModifiers) -> CGEventFlags {
        var f = CGEventFlags()
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.function) { f.insert(.maskSecondaryFn) }
        if m.contains(.capsLock) { f.insert(.maskAlphaShift) }
        return f
    }

    public static func makeKeyEvent(keyCode: UInt16, down: Bool, flags: KeyModifiers, unicode: String?) -> CGEvent? {
        guard let e = CGEvent(keyboardEventSource: source(), virtualKey: keyCode, keyDown: down) else { return nil }
        e.flags = cgFlags(flags)
        if let unicode, !unicode.isEmpty {
            let utf16 = Array(unicode.utf16)
            e.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        }
        return tag(e)
    }

    public static func makeScrollEvent(dx: Double, dy: Double) -> CGEvent? {
        tag(CGEvent(scrollWheelEvent2Source: source(), units: .pixel, wheelCount: 2,
                    wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0))
    }

    private func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }

    public func moveMouse(to point: Point) { post(Self.makeMoveEvent(to: point)) }
    public func mouseButton(_ action: ButtonAction, button: MouseButton, clickState: Int, at point: Point) {
        post(Self.makeButtonEvent(action, button: button, clickState: clickState, at: point))
    }
    public func dragMouse(to point: Point, button: MouseButton) { post(Self.makeDragEvent(to: point, button: button)) }
    public func keyEvent(keyCode: UInt16, down: Bool, flags: KeyModifiers, unicode: String?) {
        post(Self.makeKeyEvent(keyCode: keyCode, down: down, flags: flags, unicode: unicode))
    }
    public func scroll(dx: Double, dy: Double, at point: Point) { post(Self.makeScrollEvent(dx: dx, dy: dy)) }
}
