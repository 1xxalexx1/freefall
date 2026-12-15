import Foundation

public enum CostTier: String, Sendable, Codable, Equatable, CaseIterable {
    case api, local, subscription
}

public enum AgentMode: String, Sendable, Codable, Equatable, CaseIterable {
    case act, guide
}

public struct BackendCapabilities: Sendable, Equatable, Codable {
    public var supportsImages: Bool
    public var supportsToolCalls: Bool
    public var supportsStreaming: Bool
    public var costTier: CostTier
    public var latencyNote: String
    public init(supportsImages: Bool, supportsToolCalls: Bool, supportsStreaming: Bool,
                costTier: CostTier, latencyNote: String = "") {
        self.supportsImages = supportsImages
        self.supportsToolCalls = supportsToolCalls
        self.supportsStreaming = supportsStreaming
        self.costTier = costTier
        self.latencyNote = latencyNote
    }
}

public struct ToolDefinition: Sendable, Equatable, Codable {
    public var name: String
    public var description: String
    public var inputSchema: [String: JSONValue]
    public init(name: String, description: String, inputSchema: [String: JSONValue]) {
        self.name = name; self.description = description; self.inputSchema = inputSchema
    }
}

public struct SessionConfig: Sendable, Equatable, Codable {
    public var systemPrompt: String
    public var model: String
    public var effort: String?
    public var mode: AgentMode
    public var tools: [ToolDefinition]
    public init(systemPrompt: String, model: String, effort: String? = nil,
                mode: AgentMode = .act, tools: [ToolDefinition] = []) {
        self.systemPrompt = systemPrompt; self.model = model; self.effort = effort
        self.mode = mode; self.tools = tools
    }
}

public struct ToolResult: Sendable, Equatable, Codable {
    public var toolCallID: String
    public var content: String
    public var isError: Bool
    public init(toolCallID: String, content: String, isError: Bool = false) {
        self.toolCallID = toolCallID; self.content = content; self.isError = isError
    }
}

public struct TurnInput: Sendable, Equatable, Codable {
    public var text: String
    /// JPEG bytes. Never persisted; dropped after the turn.
    public var imageData: Data?
    public var imageMimeType: String?
    public var toolResults: [ToolResult]
    public init(text: String, imageData: Data? = nil, imageMimeType: String? = nil, toolResults: [ToolResult] = []) {
        self.text = text
        self.imageData = imageData
        self.imageMimeType = imageData == nil ? imageMimeType : (imageMimeType ?? "image/jpeg")
        self.toolResults = toolResults
    }
}

public struct TokenUsage: Sendable, Equatable, Codable {
    public var input: Int
    public var output: Int
    /// Cached input tokens, counted separately from `input`.
    public var cachedInput: Int
    public init(input: Int = 0, output: Int = 0, cachedInput: Int = 0) {
        self.input = input; self.output = output; self.cachedInput = cachedInput
    }
    public static let zero = TokenUsage()
    public static func + (l: TokenUsage, r: TokenUsage) -> TokenUsage {
        TokenUsage(input: l.input + r.input, output: l.output + r.output, cachedInput: l.cachedInput + r.cachedInput)
    }
}

public struct ToolCall: Sendable, Equatable, Codable {
    public var id: String
    public var name: String
    public var argumentsJSON: String
    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id; self.name = name; self.argumentsJSON = argumentsJSON
    }
}

public enum AgentEvent: Sendable, Equatable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolCall(id: String, name: String, argumentsJSON: String)
    case usage(TokenUsage)
    case status(String)
    case error(String)
}

public enum StopReason: String, Sendable, Codable, Equatable {
    case endTurn = "end_turn"
    case toolUse = "tool_use"
    case maxTokens = "max_tokens"
    case cancelled
    case error
    case other
}

public struct TurnResult: Sendable, Equatable, Codable {
    public var stopReason: StopReason
    public var usage: TokenUsage
    public var latencyMs: Int
    public var toolCalls: [ToolCall]
    public init(stopReason: StopReason, usage: TokenUsage = .zero, latencyMs: Int = 0, toolCalls: [ToolCall] = []) {
        self.stopReason = stopReason; self.usage = usage; self.latencyMs = latencyMs; self.toolCalls = toolCalls
    }
}

public protocol ModelBackend: Sendable {
    var id: String { get }
    var capabilities: BackendCapabilities { get }

    func startSession(config: SessionConfig) async throws
    func sendTurn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult
    func cancelTurn() async
    func closeSession() async
}
