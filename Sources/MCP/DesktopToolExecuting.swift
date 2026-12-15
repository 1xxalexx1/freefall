import Foundation
import FreefallCore

/// One piece of tool output content.
public enum DesktopToolContent: Sendable, Equatable, Hashable {
    case text(String)
    /// `base64` is the encoded image bytes (JPEG by default). Raw images are never persisted by this layer.
    case image(base64: String, mimeType: String)

    public static func jpeg(base64: String) -> DesktopToolContent { .image(base64: base64, mimeType: "image/jpeg") }

    /// MCP content block.
    public var jsonValue: JSONValue {
        switch self {
        case .text(let t): ["type": "text", "text": .string(t)]
        case .image(let data, let mime): ["type": "image", "data": .string(data), "mimeType": .string(mime)]
        }
    }
}

public struct DesktopToolOutput: Sendable, Equatable {
    public var content: [DesktopToolContent]
    public var isError: Bool

    public init(content: [DesktopToolContent], isError: Bool = false) {
        self.content = content; self.isError = isError
    }
    public static func text(_ text: String) -> DesktopToolOutput { .init(content: [.text(text)]) }
    public static func error(_ message: String) -> DesktopToolOutput { .init(content: [.text(message)], isError: true) }

    /// MCP `tools/call` result object.
    public var jsonValue: JSONValue {
        ["content": .array(content.map(\.jsonValue)), "isError": .bool(isError)]
    }
}

/// The single tool-execution interface shared by the in-process path and the MCP servers.
/// The Orchestrator implements it; `desktop_observe` may return text plus an optional image.
public protocol DesktopToolExecuting: Sendable {
    func executeTool(_ call: DesktopToolCall) async -> DesktopToolOutput
}

/// Used by the bridge's `--standalone` mode where no Freefall app is attached.
public struct NullDesktopExecutor: DesktopToolExecuting {
    public static let message = "Freefall app is not running"
    public init() {}
    public func executeTool(_ call: DesktopToolCall) async -> DesktopToolOutput { .error(Self.message) }
}
