import FreefallCore

public enum InterruptEvent: Sendable, Equatable {
    /// The human moved or clicked the mouse: pause the agent.
    case humanTakeover
    /// Esc pressed twice in quick succession: abort the session.
    case hardKillSwitch
}

public struct RawInputEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case mouseMoved, leftMouseDown, rightMouseDown, keyDown
    }
    public var kind: Kind
    public var location: Point
    public var keyCode: Int
    public var userData: Int64
    /// Seconds, monotonic (CGEvent timestamps converted to seconds).
    public var timestamp: Double

    public init(kind: Kind, location: Point = Point(x: 0, y: 0), keyCode: Int = 0,
                userData: Int64 = 0, timestamp: Double = 0) {
        self.kind = kind; self.location = location; self.keyCode = keyCode
        self.userData = userData; self.timestamp = timestamp
    }
}

/// Pure decision logic for the human-hijack / kill-switch tap.
///
/// Behaviour:
/// - Events stamped with `SyntheticEventTag.value` are ignored entirely (they do not set the anchor
///   or touch the Esc sequence).
/// - The first real `mouseMoved` after init/`reset()` only sets the anchor. Later moves whose
///   straight-line distance from the anchor is <= `deadzone` are ignored; beyond it -> `.humanTakeover`.
///   The anchor is never advanced, so slow drift accumulates. After a takeover the anchor stays put
///   (further moves keep reporting) until the owner calls `reset()`.
/// - Any real left/right mouse down -> `.humanTakeover`.
/// - Esc (keyCode 53) keyDown: if the previous Esc was < `killWindow` seconds earlier -> `.hardKillSwitch`
///   and the sequence is cleared (a third Esc starts a new sequence). Otherwise it becomes the new first Esc.
/// - Other keys are neutral: they neither break nor extend an Esc sequence; only the Esc-to-Esc gap matters.
public struct InterruptStateMachine: Sendable {
    public static let escKeyCode = 53
    public static let defaultDeadzone = 6.0
    public static let defaultKillWindow = 1.0

    public let deadzone: Double
    public let killWindow: Double
    private var anchor: Point?
    private var lastEscTimestamp: Double?

    public init(deadzone: Double = InterruptStateMachine.defaultDeadzone,
                killWindow: Double = InterruptStateMachine.defaultKillWindow) {
        self.deadzone = deadzone
        self.killWindow = killWindow
    }

    public mutating func reset() {
        anchor = nil
        lastEscTimestamp = nil
    }

    public mutating func process(_ event: RawInputEvent) -> InterruptEvent? {
        if event.userData == SyntheticEventTag.value { return nil }
        switch event.kind {
        case .mouseMoved:
            guard let a = anchor else {
                anchor = event.location
                return nil
            }
            let dx = event.location.x - a.x
            let dy = event.location.y - a.y
            return (dx * dx + dy * dy).squareRoot() > deadzone ? .humanTakeover : nil
        case .leftMouseDown, .rightMouseDown:
            return .humanTakeover
        case .keyDown:
            guard event.keyCode == Self.escKeyCode else { return nil }
            if let last = lastEscTimestamp, event.timestamp - last < killWindow {
                lastEscTimestamp = nil
                return .hardKillSwitch
            }
            lastEscTimestamp = event.timestamp
            return nil
        }
    }
}
