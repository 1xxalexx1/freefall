import Foundation

public enum DesktopToolName {
    public static let observe = "desktop_observe"
    public static let actBatch = "desktop_act_batch"
    public static let annotate = "desktop_annotate"
    public static let clearAnnotations = "desktop_clear_annotations"
    public static let requestConfirmation = "desktop_request_confirmation"
    public static let say = "desktop_say"
    public static let done = "desktop_done"
}

public enum DesktopToolCall: Sendable, Equatable {
    case observe(ObserveRequest)
    case actBatch(ActionBatchRequest)
    case annotate(AnnotateRequest)
    case clearAnnotations
    case requestConfirmation(ConfirmationRequest)
    case say(SayRequest)
    case done(DoneRequest)
}

public struct DesktopToolDefinition: Sendable, Equatable {
    public let name: String
    public let description: String
    public let inputSchema: [String: JSONValue]
    /// Convenience for `SessionConfig.tools`.
    public var asToolDefinition: ToolDefinition {
        ToolDefinition(name: name, description: description, inputSchema: inputSchema)
    }
}

public enum DesktopToolRegistry {
    public static let toolNames: [String] = tools.map(\.name)

    public static func definition(named name: String) -> DesktopToolDefinition? {
        tools.first { $0.name == name }
    }

    /// Decodes a tool call. Empty/blank arguments are treated as `{}`.
    public static func decode(name: String, argumentsJSON: String) throws -> DesktopToolCall {
        guard toolNames.contains(name) else { throw DesktopToolError.unknownTool(name) }
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data((trimmed.isEmpty ? "{}" : trimmed).utf8)
        let dec = JSONDecoder()
        do {
            switch name {
            case DesktopToolName.observe: return .observe(try dec.decode(ObserveRequest.self, from: data))
            case DesktopToolName.actBatch: return .actBatch(try dec.decode(ActionBatchRequest.self, from: data))
            case DesktopToolName.annotate: return .annotate(try dec.decode(AnnotateRequest.self, from: data))
            case DesktopToolName.clearAnnotations: return .clearAnnotations
            case DesktopToolName.requestConfirmation: return .requestConfirmation(try dec.decode(ConfirmationRequest.self, from: data))
            case DesktopToolName.say: return .say(try dec.decode(SayRequest.self, from: data))
            default: return .done(try dec.decode(DoneRequest.self, from: data))
            }
        } catch let e as DesktopToolError {
            throw e
        } catch {
            throw DesktopToolError.invalidArguments(tool: name, reason: String(describing: error))
        }
    }

    // MARK: Schemas

    private static let pointSchema: JSONValue = [
        "type": "object",
        "properties": ["x": ["type": "number"], "y": ["type": "number"]],
        "required": ["x", "y"],
    ]
    private static let rectSchema: JSONValue = [
        "type": "object",
        "properties": ["x": ["type": "number"], "y": ["type": "number"],
                       "width": ["type": "number"], "height": ["type": "number"]],
        "required": ["x", "y", "width", "height"],
    ]
    private static func enumSchema(_ values: [String]) -> JSONValue {
        ["type": "string", "enum": .array(values.map { .string($0) })]
    }

    private static let assertionSchema: JSONValue = [
        "type": "object",
        "properties": [
            "expect_focused_app": ["type": "string"],
            "expect_ax_element": ["type": "string"],
            "wait_for_change_ms": ["type": "integer", "minimum": 0],
        ],
    ]

    private static let stepSchema: JSONValue = [
        "type": "object",
        "description": "One action. 'action' selects the kind; supply only the fields that kind uses.",
        "properties": [
            "action": enumSchema(ActionStep.actionNames),
            "id": ["type": "string", "description": "AX element id such as e12 (click_element)"],
            "x": ["type": "number"], "y": ["type": "number"],
            "button": enumSchema(MouseButton.allCases.map(\.rawValue)),
            "clicks": ["type": "integer", "minimum": 1, "maximum": 3],
            "from": pointSchema, "to": pointSchema,
            "text": ["type": "string"], "submit": ["type": "boolean"],
            "keys": ["type": "array", "items": ["type": "string"]],
            "dx": ["type": "number"], "dy": ["type": "number"], "at": pointSchema,
            "bundle_id_or_name": ["type": "string"],
            "ms": ["type": "integer", "minimum": 0],
            "assertion": assertionSchema,
        ],
        "required": ["action"],
    ]

    private static let overlayItemSchema: JSONValue = [
        "type": "object",
        "properties": [
            "id": ["type": "string"],
            "kind": enumSchema(OverlayKind.allCases.map(\.rawValue)),
            "rect": rectSchema,
            "points": ["type": "array", "items": pointSchema],
            "text": ["type": "string"],
            "color": ["type": "string"],
        ],
        "required": ["kind"],
    ]

    public static let tools: [DesktopToolDefinition] = [
        DesktopToolDefinition(
            name: DesktopToolName.observe,
            description: "Observe the desktop: active app, window title, indexed AX tree, and optionally a screenshot.",
            inputSchema: [
                "type": "object",
                "properties": ["mode": enumSchema(ObserveMode.allCases.map(\.rawValue)), "crop": rectSchema],
                "required": ["mode"],
            ]),
        DesktopToolDefinition(
            name: DesktopToolName.actBatch,
            description: "Execute 1-6 desktop actions in order. Aborts on failed assertion or user takeover and reports progress.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "steps": ["type": "array", "minItems": 1, "maxItems": 6, "items": stepSchema],
                    "cursor_speed": enumSchema(CursorSpeed.allCases.map(\.rawValue)),
                ],
                "required": ["steps"],
            ]),
        DesktopToolDefinition(
            name: DesktopToolName.annotate,
            description: "Draw boxes, arrows, labels, spotlights, cursor halos or step captions on the click-through overlay.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "items": ["type": "array", "items": overlayItemSchema],
                    "duration_ms": ["type": "integer", "minimum": 0],
                ],
                "required": ["items"],
            ]),
        DesktopToolDefinition(
            name: DesktopToolName.clearAnnotations,
            description: "Remove all overlay annotations.",
            inputSchema: ["type": "object", "properties": [:]]),
        DesktopToolDefinition(
            name: DesktopToolName.requestConfirmation,
            description: "Pause and ask the user to confirm or cancel a risky action.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "summary": ["type": "string"],
                    "risk": enumSchema(ConfirmationRisk.allCases.map(\.rawValue)),
                    "details": ["type": "string"],
                ],
                "required": ["summary", "risk", "details"],
            ]),
        DesktopToolDefinition(
            name: DesktopToolName.say,
            description: "Show a short speech bubble to the user next to the cursor. Use sparingly for brief progress or answers.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "message": ["type": "string"],
                    "duration_ms": ["type": "integer", "minimum": 0],
                ],
                "required": ["message"],
            ]),
        DesktopToolDefinition(
            name: DesktopToolName.done,
            description: "Declare the task finished with a short summary.",
            inputSchema: [
                "type": "object",
                "properties": ["summary": ["type": "string"]],
                "required": ["summary"],
            ]),
    ]
}
