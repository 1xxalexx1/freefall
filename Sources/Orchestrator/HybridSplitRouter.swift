import Foundation
import FreefallCore
import Safety

/// Routing thresholds for the System 2 (Planner) / System 1 (Executor) split.
public struct SplitRoutingPolicy: Sendable, Equatable {
    /// Maximum consecutive System 1 failures/retries before escalating to System 2.
    public var maxSystem1Retries: Int
    /// Minimum interactive AX nodes required to stay on System 1 (below this -> opaque canvas -> System 2).
    public var minAXNodesForSystem1: Int

    public init(maxSystem1Retries: Int = 2, minAXNodesForSystem1: Int = 5) {
        self.maxSystem1Retries = max(1, maxSystem1Retries)
        self.minAXNodesForSystem1 = max(0, minAXNodesForSystem1)
    }
}

/// Reason a turn was escalated from System 1 back to System 2.
public enum SplitEscalationReason: String, Sendable, Equatable {
    case assertionFailure = "assertion_failure"
    case opaqueCanvas = "opaque_canvas"
    case safetyVerdict = "safety_verdict"
    case maxSystem1RetriesExceeded = "max_system1_retries_exceeded"
    case executorError = "executor_error"
}

/// Separate cost, latency, turn count, and escalation accounting for Hybrid S2/S1 routing.
public struct SplitMetrics: Sendable, Equatable {
    public var system2CostUSD: Double
    public var system1CostUSD: Double
    public var system2LatencyMs: Int
    public var system1LatencyMs: Int
    public var system2Turns: Int
    public var system1Turns: Int
    public var escalations: Int
    public var lastEscalationReason: SplitEscalationReason?

    public init(
        system2CostUSD: Double = 0,
        system1CostUSD: Double = 0,
        system2LatencyMs: Int = 0,
        system1LatencyMs: Int = 0,
        system2Turns: Int = 0,
        system1Turns: Int = 0,
        escalations: Int = 0,
        lastEscalationReason: SplitEscalationReason? = nil
    ) {
        self.system2CostUSD = system2CostUSD
        self.system1CostUSD = system1CostUSD
        self.system2LatencyMs = system2LatencyMs
        self.system1LatencyMs = system1LatencyMs
        self.system2Turns = system2Turns
        self.system1Turns = system1Turns
        self.escalations = escalations
        self.lastEscalationReason = lastEscalationReason
    }

    public var totalCostUSD: Double { system2CostUSD + system1CostUSD }
    public var totalLatencyMs: Int { system2LatencyMs + system1LatencyMs }
}

private final class LockedStringBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ delta: String) {
        lock.withLock { text += delta }
    }

    func value() -> String {
        lock.withLock { text }
    }
}

/// Coordinates a high-reasoning System 2 planner with a fast/cheap System 1 AX executor.
///
/// Implements `ModelBackend` so it drops directly into `SessionOrchestrator`:
/// - System 2 plans subgoals (JSON `{"subgoals":[...]}` or tool calls) and handles recovery / opaque canvases.
/// - System 1 executes routine AX-only `desktop_act_batch` turns at low latency/cost.
/// - Automatically escalates back to System 2 on:
///   (a) `act_batch` assertion failure,
///   (b) opaque canvas (`interactiveCount < minAXNodesForSystem1`),
///   (c) safety `.confirm` or `.blocked` verdict, or
///   (d) System 1 exceeding `maxSystem1Retries`.
public actor HybridSplitRouter: ModelBackend {
    public nonisolated let id: String
    public nonisolated let capabilities: BackendCapabilities

    private let planner: any ModelBackend
    private let executor: any ModelBackend
    private let plannerModel: String
    private let executorModel: String
    public let policy: SplitRoutingPolicy
    private let pricing: PricingCatalog
    private let plannerCostTierOverride: CostTier?
    private let executorCostTierOverride: CostTier?

    private enum Tier { case system2, system1 }
    private var activeTier: Tier = .system2
    private var inFlightTier: Tier?
    private var pendingSubgoals: [String] = []
    private var system1Retries: Int = 0
    private var lastInteractiveCount: Int = Int.max
    private var pendingEscalation: SplitEscalationReason?
    private var metrics = SplitMetrics()

    public init(
        planner: any ModelBackend,
        executor: any ModelBackend,
        plannerModel: String? = nil,
        executorModel: String? = nil,
        policy: SplitRoutingPolicy = SplitRoutingPolicy(),
        pricing: PricingCatalog = .standard,
        plannerCostTierOverride: CostTier? = nil,
        executorCostTierOverride: CostTier? = nil,
        id: String = "hybrid-split"
    ) {
        self.id = id
        self.planner = planner
        self.executor = executor
        self.plannerModel = plannerModel ?? planner.id
        self.executorModel = executorModel ?? executor.id
        self.policy = policy
        self.pricing = pricing
        self.plannerCostTierOverride = plannerCostTierOverride
        self.executorCostTierOverride = executorCostTierOverride
        self.capabilities = BackendCapabilities(
            supportsImages: planner.capabilities.supportsImages,
            supportsToolCalls: true,
            supportsStreaming: planner.capabilities.supportsStreaming || executor.capabilities.supportsStreaming,
            costTier: plannerCostTierOverride ?? planner.capabilities.costTier,
            latencyNote: "Hybrid S2 (\(self.plannerModel)) / S1 (\(self.executorModel))"
        )
    }

    // MARK: - Escalation Signals

    public func reportObservation(interactiveCount: Int) {
        lastInteractiveCount = interactiveCount
        if interactiveCount < policy.minAXNodesForSystem1 {
            scheduleEscalation(.opaqueCanvas)
        }
    }

    public func reportSafetyVerdict(_ verdict: SafetyVerdict) {
        switch verdict.level {
        case .confirm, .blocked:
            scheduleEscalation(.safetyVerdict)
        case .safe:
            break
        }
    }

    public func reportBatchResult(_ result: ActionBatchResult) {
        if result.failedStep != nil {
            system1Retries += 1
            if system1Retries >= policy.maxSystem1Retries {
                scheduleEscalation(.maxSystem1RetriesExceeded)
            } else {
                scheduleEscalation(.assertionFailure)
            }
        } else {
            system1Retries = 0
        }
    }

    public func currentMetrics() -> SplitMetrics {
        metrics
    }

    // MARK: - ModelBackend

    public func startSession(config: SessionConfig) async throws {
        activeTier = .system2
        inFlightTier = nil
        pendingSubgoals.removeAll()
        system1Retries = 0
        lastInteractiveCount = Int.max
        pendingEscalation = nil
        metrics = SplitMetrics()

        var plannerConfig = config
        plannerConfig.model = plannerModel
        var executorConfig = config
        executorConfig.model = executorModel

        try await planner.startSession(config: plannerConfig)
        try await executor.startSession(config: executorConfig)
    }

    public func sendTurn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult {
        // Check fallback escalation signals from tool results or screen richness when not already reported.
        if pendingEscalation == nil {
            if lastInteractiveCount < policy.minAXNodesForSystem1 {
                scheduleEscalation(.opaqueCanvas)
            } else if turn.toolResults.contains(where: { $0.isError && $0.content.lowercased().contains("safety") }) {
                scheduleEscalation(.safetyVerdict)
            } else if turn.toolResults.contains(where: { $0.isError && $0.content.lowercased().contains("act_batch failed") }) {
                system1Retries += 1
                scheduleEscalation(system1Retries >= policy.maxSystem1Retries ? .maxSystem1RetriesExceeded : .assertionFailure)
            }
        }

        if let reason = pendingEscalation {
            pendingEscalation = nil
            if activeTier == .system1 || reason == .opaqueCanvas || reason == .safetyVerdict {
                metrics.escalations += 1
                metrics.lastEscalationReason = reason
            }
            activeTier = .system2
            system1Retries = 0
        }

        if activeTier == .system2 {
            return try await runSystem2Turn(turn, onEvent: onEvent)
        }

        return try await runSystem1Turn(turn, onEvent: onEvent)
    }

    public func cancelTurn() async {
        switch inFlightTier {
        case .system2:
            await planner.cancelTurn()
        case .system1:
            await executor.cancelTurn()
        case nil:
            await planner.cancelTurn()
            await executor.cancelTurn()
        }
    }

    public func closeSession() async {
        await planner.closeSession()
        await executor.closeSession()
    }

    // MARK: - Tier Execution

    private func runSystem2Turn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult {
        inFlightTier = .system2
        defer { inFlightTier = nil }

        let buffer = LockedStringBuffer()
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await planner.sendTurn(turn) { event in
            if case .textDelta(let delta) = event {
                buffer.append(delta)
            }
            await onEvent(event)
        }
        let measuredMs = Self.elapsedMs(since: start, on: clock)
        let latencyMs = max(result.latencyMs, measuredMs)
        let tier = plannerCostTierOverride ?? planner.capabilities.costTier
        let cost = pricing.cost(model: plannerModel, usage: result.usage, tier: tier) ?? 0

        metrics.system2Turns += 1
        metrics.system2LatencyMs += latencyMs
        metrics.system2CostUSD += cost

        guard result.stopReason != .cancelled else { return result }

        // If System 2 emitted a subgoal plan without tool calls, hand off immediately to System 1.
        if result.toolCalls.isEmpty, let subgoals = Self.extractSubgoals(from: buffer.value()), !subgoals.isEmpty {
            pendingSubgoals = subgoals
            if lastInteractiveCount >= policy.minAXNodesForSystem1 {
                activeTier = .system1
                let execResult = try await runSystem1Turn(
                    TurnInput(text: turn.text, imageData: nil, toolResults: turn.toolResults),
                    onEvent: onEvent
                )
                return TurnResult(
                    stopReason: execResult.stopReason,
                    usage: result.usage + execResult.usage,
                    latencyMs: latencyMs + execResult.latencyMs,
                    toolCalls: execResult.toolCalls
                )
            }
        }

        // If System 2 issued non-terminal tool calls on an AX-rich screen, delegate subsequent steps to System 1.
        let isDone = result.toolCalls.contains { $0.name == DesktopToolName.done }
        if !isDone, !result.toolCalls.isEmpty, lastInteractiveCount >= policy.minAXNodesForSystem1 {
            activeTier = .system1
        }
        return result
    }

    private func runSystem1Turn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult {
        inFlightTier = .system1
        defer { inFlightTier = nil }

        // System 1 always runs AX-only (no image bytes) for minimum latency and cost.
        var promptText = turn.text
        if !pendingSubgoals.isEmpty {
            let subgoal = pendingSubgoals.removeFirst()
            promptText = promptText.isEmpty ? "Execute subgoal: \(subgoal)" : "Subgoal: \(subgoal)\n\(promptText)"
        }
        let axOnlyTurn = TurnInput(text: promptText, imageData: nil, imageMimeType: nil, toolResults: turn.toolResults)

        let clock = ContinuousClock()
        let start = clock.now
        do {
            let result = try await executor.sendTurn(axOnlyTurn, onEvent: onEvent)
            let measuredMs = Self.elapsedMs(since: start, on: clock)
            let latencyMs = max(result.latencyMs, measuredMs)
            let tier = executorCostTierOverride ?? executor.capabilities.costTier
            let cost = pricing.cost(model: executorModel, usage: result.usage, tier: tier) ?? 0

            metrics.system1Turns += 1
            metrics.system1LatencyMs += latencyMs
            metrics.system1CostUSD += cost

            if result.stopReason == .error {
                return try await escalateFromSystem1Failure(originalTurn: turn, onEvent: onEvent)
            }
            return result
        } catch {
            return try await escalateFromSystem1Failure(originalTurn: turn, onEvent: onEvent)
        }
    }

    private func escalateFromSystem1Failure(
        originalTurn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult {
        system1Retries += 1
        let reason: SplitEscalationReason = system1Retries >= policy.maxSystem1Retries
            ? .maxSystem1RetriesExceeded
            : .executorError
        metrics.escalations += 1
        metrics.lastEscalationReason = reason
        activeTier = .system2
        system1Retries = 0
        return try await runSystem2Turn(originalTurn, onEvent: onEvent)
    }

    private func scheduleEscalation(_ reason: SplitEscalationReason) {
        pendingEscalation = reason
    }

    // MARK: - Subgoal Parsing

    private struct SubgoalPlan: Decodable {
        let subgoals: [String]
    }

    static func extractSubgoals(from text: String) -> [String]? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        let slice = String(text[start...end])
        guard let data = slice.data(using: .utf8),
              let plan = try? JSONDecoder().decode(SubgoalPlan.self, from: data),
              !plan.subgoals.isEmpty else {
            return nil
        }
        return plan.subgoals
    }

    private static func elapsedMs(since start: ContinuousClock.Instant, on clock: ContinuousClock) -> Int {
        let c = (clock.now - start).components
        let ms = Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}
