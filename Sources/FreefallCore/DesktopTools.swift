import Foundation

public enum DesktopToolError: Error, Sendable, Equatable {
    case invalidStepCount(Int)
    case unknownTool(String)
    case invalidArguments(tool: String, reason: String)
}

public enum MouseButton: String, Sendable, Codable, Equatable, CaseIterable {
    case left, right, middle
}

public enum CursorSpeed: String, Sendable, Codable, Equatable, CaseIterable {
    case instant, fast, human
}

public enum ObserveMode: String, Sendable, Codable, Equatable, CaseIterable {
    case ax
    case axVision = "ax+vision"
    case windowVision = "window_vision"
}

public struct ObserveRequest: Sendable, Equatable, Codable {
    public var mode: ObserveMode
    public var crop: Rect?
    public init(mode: ObserveMode, crop: Rect? = nil) { self.mode = mode; self.crop = crop }
}

/// Optional local post-condition checked after a step.
public struct ActionAssertion: Sendable, Equatable, Codable {
    public var expectFocusedApp: String?
    public var expectAXElement: String?
    public var waitForChangeMs: Int?
    public init(expectFocusedApp: String? = nil, expectAXElement: String? = nil, waitForChangeMs: Int? = nil) {
        self.expectFocusedApp = expectFocusedApp
        self.expectAXElement = expectAXElement
        self.waitForChangeMs = waitForChangeMs
    }
    enum CodingKeys: String, CodingKey {
        case expectFocusedApp = "expect_focused_app"
        case expectAXElement = "expect_ax_element"
        case waitForChangeMs = "wait_for_change_ms"
    }
}

/// One step of an act_batch. Wire form: `{"action": "<name>", ...fields, "assertion": {...}?}`.
public enum ActionStep: Sendable, Equatable, Codable {
    case clickElement(id: String, button: MouseButton = .left, clicks: Int = 1, assertion: ActionAssertion? = nil)
    case clickXY(x: Double, y: Double, button: MouseButton = .left, clicks: Int = 1, assertion: ActionAssertion? = nil)
    case drag(from: Point, to: Point, assertion: ActionAssertion? = nil)
    case typeText(text: String, submit: Bool = false, assertion: ActionAssertion? = nil)
    case hotkey(keys: [String], assertion: ActionAssertion? = nil)
    case scroll(dx: Double, dy: Double, at: Point? = nil, assertion: ActionAssertion? = nil)
    case focusApp(bundleIDOrName: String, assertion: ActionAssertion? = nil)
    case wait(ms: Int, assertion: ActionAssertion? = nil)

    public static let actionNames = ["click_element", "click_xy", "drag", "type_text", "hotkey", "scroll", "focus_app", "wait"]

    public var actionName: String {
        switch self {
        case .clickElement: "click_element"
        case .clickXY: "click_xy"
        case .drag: "drag"
        case .typeText: "type_text"
        case .hotkey: "hotkey"
        case .scroll: "scroll"
        case .focusApp: "focus_app"
        case .wait: "wait"
        }
    }

    public var assertion: ActionAssertion? {
        switch self {
        case .clickElement(_, _, _, let a), .clickXY(_, _, _, _, let a), .drag(_, _, let a),
             .typeText(_, _, let a), .hotkey(_, let a), .scroll(_, _, _, let a),
             .focusApp(_, let a), .wait(_, let a):
            return a
        }
    }

    enum CodingKeys: String, CodingKey {
        case action, id, button, clicks, x, y, from, to, text, submit, keys, dx, dy, at, ms, assertion
        case bundleIDOrName = "bundle_id_or_name"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .action)
        let a = try c.decodeIfPresent(ActionAssertion.self, forKey: .assertion)
        switch name {
        case "click_element":
            self = .clickElement(id: try c.decode(String.self, forKey: .id),
                                 button: try c.decodeIfPresent(MouseButton.self, forKey: .button) ?? .left,
                                 clicks: try c.decodeIfPresent(Int.self, forKey: .clicks) ?? 1, assertion: a)
        case "click_xy":
            self = .clickXY(x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y),
                            button: try c.decodeIfPresent(MouseButton.self, forKey: .button) ?? .left,
                            clicks: try c.decodeIfPresent(Int.self, forKey: .clicks) ?? 1, assertion: a)
        case "drag":
            self = .drag(from: try c.decode(Point.self, forKey: .from), to: try c.decode(Point.self, forKey: .to), assertion: a)
        case "type_text":
            self = .typeText(text: try c.decode(String.self, forKey: .text),
                             submit: try c.decodeIfPresent(Bool.self, forKey: .submit) ?? false, assertion: a)
        case "hotkey":
            self = .hotkey(keys: try c.decode([String].self, forKey: .keys), assertion: a)
        case "scroll":
            self = .scroll(dx: try c.decodeIfPresent(Double.self, forKey: .dx) ?? 0,
                           dy: try c.decodeIfPresent(Double.self, forKey: .dy) ?? 0,
                           at: try c.decodeIfPresent(Point.self, forKey: .at), assertion: a)
        case "focus_app":
            self = .focusApp(bundleIDOrName: try c.decode(String.self, forKey: .bundleIDOrName), assertion: a)
        case "wait":
            self = .wait(ms: try c.decode(Int.self, forKey: .ms), assertion: a)
        default:
            throw DecodingError.dataCorruptedError(forKey: .action, in: c, debugDescription: "Unknown action '\(name)'")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(actionName, forKey: .action)
        try c.encodeIfPresent(assertion, forKey: .assertion)
        switch self {
        case .clickElement(let id, let button, let clicks, _):
            try c.encode(id, forKey: .id); try c.encode(button, forKey: .button); try c.encode(clicks, forKey: .clicks)
        case .clickXY(let x, let y, let button, let clicks, _):
            try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
            try c.encode(button, forKey: .button); try c.encode(clicks, forKey: .clicks)
        case .drag(let from, let to, _):
            try c.encode(from, forKey: .from); try c.encode(to, forKey: .to)
        case .typeText(let text, let submit, _):
            try c.encode(text, forKey: .text); try c.encode(submit, forKey: .submit)
        case .hotkey(let keys, _):
            try c.encode(keys, forKey: .keys)
        case .scroll(let dx, let dy, let at, _):
            try c.encode(dx, forKey: .dx); try c.encode(dy, forKey: .dy); try c.encodeIfPresent(at, forKey: .at)
        case .focusApp(let name, _):
            try c.encode(name, forKey: .bundleIDOrName)
        case .wait(let ms, _):
            try c.encode(ms, forKey: .ms)
        }
    }
}

public struct ActionBatchRequest: Sendable, Equatable, Codable {
    public static let stepRange = 1...6
    public let steps: [ActionStep]
    public let cursorSpeed: CursorSpeed?

    /// Throws `DesktopToolError.invalidStepCount` unless 1...6 steps.
    public init(steps: [ActionStep], cursorSpeed: CursorSpeed? = nil) throws {
        guard Self.stepRange.contains(steps.count) else { throw DesktopToolError.invalidStepCount(steps.count) }
        self.steps = steps
        self.cursorSpeed = cursorSpeed
    }

    enum CodingKeys: String, CodingKey { case steps; case cursorSpeed = "cursor_speed" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(steps: try c.decode([ActionStep].self, forKey: .steps),
                      cursorSpeed: try c.decodeIfPresent(CursorSpeed.self, forKey: .cursorSpeed))
    }
}

public struct ActionBatchResult: Sendable, Equatable, Codable {
    public var completed: Int
    public var total: Int
    public var failedStep: Int?
    public var message: String
    public init(completed: Int, total: Int, failedStep: Int? = nil, message: String) {
        self.completed = completed; self.total = total; self.failedStep = failedStep; self.message = message
    }
    enum CodingKeys: String, CodingKey { case completed, total, message; case failedStep = "failed_step" }
}

public enum OverlayKind: String, Sendable, Codable, Equatable, CaseIterable {
    case box, arrow, label, spotlight
    case cursorHalo = "cursor_halo"
    case stepCaption = "step_caption"
}

public struct OverlayItem: Sendable, Equatable, Codable {
    public var id: String?
    public var kind: OverlayKind
    public var rect: Rect?
    /// Arrow: from/to; cursorHalo: single point; label/stepCaption: anchor.
    public var points: [Point]?
    public var text: String?
    /// CSS-style hex string, e.g. "#FF3B30".
    public var color: String?
    public init(id: String? = nil, kind: OverlayKind, rect: Rect? = nil, points: [Point]? = nil,
                text: String? = nil, color: String? = nil) {
        self.id = id; self.kind = kind; self.rect = rect; self.points = points; self.text = text; self.color = color
    }
}

public struct AnnotateRequest: Sendable, Equatable, Codable {
    public var items: [OverlayItem]
    public var durationMs: Int?
    public init(items: [OverlayItem], durationMs: Int? = nil) { self.items = items; self.durationMs = durationMs }
    enum CodingKeys: String, CodingKey { case items; case durationMs = "duration_ms" }
}

public enum ConfirmationRisk: String, Sendable, Codable, Equatable, CaseIterable {
    case medium, high
}

public struct ConfirmationRequest: Sendable, Equatable, Codable {
    public var summary: String
    public var risk: ConfirmationRisk
    public var details: String
    public init(summary: String, risk: ConfirmationRisk, details: String) {
        self.summary = summary; self.risk = risk; self.details = details
    }
}

public struct SayRequest: Codable, Sendable, Equatable {
    public var message: String
    public var durationMs: Int?
    public init(message: String, durationMs: Int? = nil) { self.message = message; self.durationMs = durationMs }
    enum CodingKeys: String, CodingKey { case message; case durationMs = "duration_ms" }
}

public struct DoneRequest: Sendable, Equatable, Codable {
    public var summary: String
    public init(summary: String) { self.summary = summary }
}
