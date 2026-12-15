import Foundation
import FreefallCore
import Safety

/// Lifecycle phase of the Freefall session orchestrator.
public enum OrchestratorPhase: String, Sendable, Codable, Equatable, CaseIterable {
    case idle
    case listening
    case observing
    case thinking
    case acting
    case awaitingConfirmation
    case pausedByHuman
    case guiding
    case completed
    case error
}

/// One entry in the full conversation / comms transcript (distinct from the short pill `statusText`).
public struct ConversationMessage: Sendable, Equatable, Identifiable {
    public enum Role: String, Sendable, Equatable, Codable {
        case user, assistant, system
    }

    public var id: UUID
    public var role: Role
    public var text: String
    /// Concise executed-tool summaries for this turn (e.g. "Focused Blender", "Clicked e3").
    public var steps: [String]
    public var isStreaming: Bool
    public var timestamp: Date

    public init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        steps: [String] = [],
        isStreaming: Bool = false,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.steps = steps
        self.isStreaming = isStreaming
        self.timestamp = timestamp
    }
}

/// Short Skydive-style speech bubble emitted by the agent via `desktop_say` (or `desktop_done`).
public struct AgentBubble: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var text: String
    public var durationMs: Int
    public init(id: UUID = UUID(), text: String, durationMs: Int = 4500) {
        self.id = id; self.text = text; self.durationMs = durationMs
    }
}

/// Live snapshot of session state, latency, token usage, cost, and safety/pause status for the HUD.
public struct TelemetrySnapshot: Sendable, Equatable {
    public var phase: OrchestratorPhase
    public var statusText: String
    public var mode: AgentMode
    public var latencyMs: Int
    public var turnCount: Int
    public var perceptionMs: Int
    public var modelMs: Int
    public var executionMs: Int
    public var tokensIn: Int
    public var tokensOut: Int
    public var cachedTokensIn: Int
    public var costUSD: Double
    public var system2CostUSD: Double
    public var system1CostUSD: Double
    public var system2LatencyMs: Int
    public var system1LatencyMs: Int
    public var hybridSplitActive: Bool
    public var pausedReason: String?
    public var activeConfirmation: PendingConfirmation?
    public var lastSummary: String?
    /// Full conversation transcript (user instructions, streamed assistant text, step chips).
    public var messages: [ConversationMessage]
    /// Assistant text of the in-flight turn, updated per streamed chunk; empty when idle.
    public var streamingAssistantText: String
    /// Current agent speech bubble, if any.
    public var activeBubble: AgentBubble?

    public init(
        phase: OrchestratorPhase = .idle,
        statusText: String = "Ready",
        mode: AgentMode = .act,
        latencyMs: Int = 0,
        turnCount: Int = 0,
        perceptionMs: Int = 0,
        modelMs: Int = 0,
        executionMs: Int = 0,
        tokensIn: Int = 0,
        tokensOut: Int = 0,
        cachedTokensIn: Int = 0,
        costUSD: Double = 0,
        system2CostUSD: Double = 0,
        system1CostUSD: Double = 0,
        system2LatencyMs: Int = 0,
        system1LatencyMs: Int = 0,
        hybridSplitActive: Bool = false,
        pausedReason: String? = nil,
        activeConfirmation: PendingConfirmation? = nil,
        lastSummary: String? = nil,
        messages: [ConversationMessage] = [],
        streamingAssistantText: String = "",
        activeBubble: AgentBubble? = nil
    ) {
        self.phase = phase
        self.statusText = statusText
        self.mode = mode
        self.latencyMs = latencyMs
        self.turnCount = turnCount
        self.perceptionMs = perceptionMs
        self.modelMs = modelMs
        self.executionMs = executionMs
        self.tokensIn = tokensIn
        self.tokensOut = tokensOut
        self.cachedTokensIn = cachedTokensIn
        self.costUSD = costUSD
        self.system2CostUSD = system2CostUSD
        self.system1CostUSD = system1CostUSD
        self.system2LatencyMs = system2LatencyMs
        self.system1LatencyMs = system1LatencyMs
        self.hybridSplitActive = hybridSplitActive
        self.pausedReason = pausedReason
        self.activeConfirmation = activeConfirmation
        self.lastSummary = lastSummary
        self.messages = messages
        self.streamingAssistantText = streamingAssistantText
        self.activeBubble = activeBubble
    }
}

public extension SpeedProfile {
    /// Maximum number of action steps allowed in a single `desktop_act_batch` execution.
    var maxStepsPerBatch: Int {
        switch self {
        case .careful: return 1
        case .default: return 4
        case .fastest: return 6
        }
    }

    /// Default model effort when the session config does not set one.
    var defaultEffort: String {
        switch self {
        case .fastest, .default: return "low"
        case .careful: return "medium"
        }
    }

    /// Default cursor speed for this speed profile.
    var defaultCursorSpeed: CursorSpeed {
        switch self {
        case .careful: return .human
        case .default: return .fast
        case .fastest: return .instant
        }
    }
}
