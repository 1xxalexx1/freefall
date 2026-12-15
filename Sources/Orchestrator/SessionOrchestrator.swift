import Foundation
import FreefallCore
import Safety
import Perception
import Control
import Overlay
import MCP
import Backends
import Voice

/// Interruptible session state machine coordinating perception, model turns,
/// tool execution, safety confirmations, human takeover, voice barge-in, and telemetry.
public actor SessionOrchestrator {
    public static let pausedByHumanStatus = "Paused — you have control"

    public nonisolated let telemetryStream: AsyncStream<TelemetrySnapshot>
    private let telemetryContinuation: AsyncStream<TelemetrySnapshot>.Continuation

    private let dispatcher: DesktopToolDispatcher
    private let auditLogger: AuditLogger?
    private let pricing: PricingCatalog
    private let maxTurnsPerInstruction: Int
    private let interruptMonitor: InterruptMonitor?
    private let voiceController: VoiceSessionController?

    private var backend: (any ModelBackend)?
    private var modelName: String = ""
    private var costTierOverride: CostTier?
    private var sessionID: String = UUID().uuidString
    private var mode: AgentMode = .act
    private var speedProfile: SpeedProfile = .default

    private var snapshot = TelemetrySnapshot()
    private var turnGeneration: UInt64 = 0
    private var isPausedByHuman = false
    private var activeTurnTask: Task<TelemetrySnapshot, Never>?
    private var interruptListenerTask: Task<Void, Never>?
    private var voiceListenerTask: Task<Void, Never>?
    private var pendingVoiceTranscript: String?
    private var speculativeTracker = SpeculativeIntentRouter.PrefocusTracker()
    private var typedBargeInSuppressUntil: ContinuousClock.Instant?
    private var saidThisTurn = false
    private var phaseBeforeConfirmation: OrchestratorPhase = .acting
    private var sessionActive = false
    private var activeAssistantIndex: Int?
    private var seenToolCallIDs = Set<String>()
    /// `<prior_conversation>` recap to prepend to the first turn sent to a freshly started backend
    /// instance, so switching models (or recreating the backend) mid-conversation keeps context.
    private var pendingPriorTurns: String?

    public static let priorTurnsLimit = 8
    public static let priorTurnCharLimit = 600
    /// Window after a typed prompt starts during which ambient `.speechStarted` barge-in is ignored
    /// when voice is active, preventing keyboard/room noise from dropping typed instructions.
    public static let typedBargeInSuppressWindowMs = 1200

    public init(
        dispatcher: DesktopToolDispatcher,
        auditLogger: AuditLogger? = nil,
        pricing: PricingCatalog = .standard,
        maxTurnsPerInstruction: Int = 16,
        interruptMonitor: InterruptMonitor? = nil,
        voiceController: VoiceSessionController? = nil
    ) {
        let (stream, continuation) = AsyncStream<TelemetrySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(64))
        self.telemetryStream = stream
        self.telemetryContinuation = continuation
        self.dispatcher = dispatcher
        self.auditLogger = auditLogger
        self.pricing = pricing
        self.maxTurnsPerInstruction = max(1, maxTurnsPerInstruction)
        self.interruptMonitor = interruptMonitor
        self.voiceController = voiceController
    }

    public var currentSnapshot: TelemetrySnapshot {
        snapshot
    }

    // MARK: - System Prompt

    public static func defaultSystemPrompt(mode: AgentMode) -> String {
        let base = """
        You are Freefall, a fast macOS desktop assistant.
        Tools: desktop_observe(mode,crop?), desktop_act_batch(steps,cursor_speed?), desktop_annotate(items,duration_ms?), desktop_clear_annotations(), desktop_request_confirmation(summary,risk,details), desktop_say(message,duration_ms?), desktop_done(summary).
        Rules:
        - Batch 2-6 safe steps per desktop_act_batch; prefer shortcuts (cmd+t, cmd+l, return, tab) and click_element(id) over click_xy.
        - Start AX-only; call desktop_observe(mode:"window_vision") when pixels are needed (or after focusing canvas/3D apps like Blender, Figma, Excalidraw).
        - Verify final state with desktop_observe before desktop_done.
        - NEVER narrate obvious completed actions (e.g., do not say "I opened Blender" when Blender is already visible on screen). Call desktop_say ONLY when answering a question, reporting a blocker, or telling the user something not visible on screen. Otherwise finish silently with desktop_done.
        - Never read passwords or secure fields. Keep text minimal.
        """
        switch mode {
        case .act:
            return base + "\nMode: ACT. Execute UI actions via desktop_act_batch and highlight with desktop_annotate."
        case .guide:
            return base + "\nMode: GUIDE (STRICT). Never call desktop_act_batch, move cursor, or press keys. Only observe, annotate, and call desktop_done."
        }
    }

    // MARK: - Session Lifecycle

    public func startSession(
        backend: any ModelBackend,
        mode: AgentMode = .act,
        speedProfile: SpeedProfile = .default,
        systemPrompt: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        costTierOverride: CostTier? = nil
    ) async throws {
        await cancelActiveTurnOnly()
        interruptListenerTask?.cancel()
        voiceListenerTask?.cancel()

        self.backend = backend
        self.mode = mode
        self.speedProfile = speedProfile
        self.modelName = model ?? backend.id
        self.costTierOverride = costTierOverride
        self.sessionID = UUID().uuidString
        self.isPausedByHuman = false
        self.pendingVoiceTranscript = nil
        self.speculativeTracker.reset()
        self.typedBargeInSuppressUntil = nil
        self.sessionActive = true

        await dispatcher.setMode(mode)
        await dispatcher.setSpeedProfile(speedProfile)
        await dispatcher.resetCancellation()
        await installDispatcherHooks()

        let config = SessionConfig(
            systemPrompt: systemPrompt ?? Self.defaultSystemPrompt(mode: mode),
            model: self.modelName,
            effort: effort ?? speedProfile.defaultEffort,
            mode: mode,
            tools: DesktopToolRegistry.tools.map(\.asToolDefinition)
        )
        try await backend.startSession(config: config)

        // The logical conversation outlives backend instances: keep the transcript and hand the
        // new backend a concise recap on its first turn.
        let preservedMessages = snapshot.messages.filter { !$0.isStreaming }
        pendingPriorTurns = Self.priorTurnsSummary(preservedMessages)
        snapshot = TelemetrySnapshot(
            phase: .idle,
            statusText: "Ready",
            mode: mode,
            hybridSplitActive: backend is HybridSplitRouter,
            messages: preservedMessages
        )
        publishTelemetry()

        if let interruptMonitor {
            interruptListenerTask = Task { [weak self] in
                for await event in interruptMonitor.events {
                    guard !Task.isCancelled, let self else { break }
                    await self.handleInterrupt(event)
                }
            }
        }
        if let voiceController {
            voiceListenerTask = Task { [weak self] in
                for await event in voiceController.events {
                    guard !Task.isCancelled, let self else { break }
                    await self.handleVoiceEvent(event)
                }
            }
        }
    }

    public func closeSession(status: String = "Closed") async {
        sessionActive = false
        turnGeneration &+= 1
        speculativeTracker.reset()
        typedBargeInSuppressUntil = nil
        interruptListenerTask?.cancel()
        interruptListenerTask = nil
        voiceListenerTask?.cancel()
        voiceListenerTask = nil
        await cancelActiveTurnOnly()
        await dispatcher.clearOverlays()
        await backend?.closeSession()
        backend = nil
        snapshot.phase = .idle
        snapshot.statusText = status
        snapshot.activeConfirmation = nil
        publishTelemetry()
    }

    public func cancelActiveTurn() async {
        await cancelActiveTurnOnly()
    }

    /// Forgets the conversation transcript (e.g. the user cleared the comms panel or started over).
    public func clearConversation() {
        snapshot.messages.removeAll()
        snapshot.streamingAssistantText = ""
        activeAssistantIndex = nil
        pendingPriorTurns = nil
        publishTelemetry()
    }

    /// Builds a `<prior_conversation>` block from the last user/assistant exchanges, or nil when empty.
    public static func priorTurnsSummary(_ messages: [ConversationMessage]) -> String? {
        var pairs: [(user: String, assistant: String)] = []
        for message in messages {
            switch message.role {
            case .user:
                pairs.append((user: clip(message.text), assistant: ""))
            case .assistant:
                guard !pairs.isEmpty else { continue }
                var reply = message.text
                if !message.steps.isEmpty {
                    let steps = "[did: \(message.steps.joined(separator: ", "))]"
                    reply = reply.isEmpty ? steps : reply + " " + steps
                }
                let combined = pairs[pairs.count - 1].assistant.isEmpty ? reply : pairs[pairs.count - 1].assistant + " " + reply
                pairs[pairs.count - 1].assistant = clip(combined)
            case .system:
                continue
            }
        }
        pairs = pairs.filter { !$0.user.isEmpty }
        guard !pairs.isEmpty else { return nil }
        let recent = pairs.suffix(priorTurnsLimit)
        var lines = [
            "<prior_conversation>",
            "Earlier in this same conversation (continue naturally and treat this as your own memory):",
        ]
        for pair in recent {
            lines.append("User: \(pair.user)")
            lines.append("Assistant: \(pair.assistant.isEmpty ? "(interrupted before replying)" : pair.assistant)")
        }
        lines.append("</prior_conversation>")
        return lines.joined(separator: "\n")
    }

    private static func clip(_ text: String) -> String {
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard flat.count > priorTurnCharLimit else { return flat }
        var cut = String(flat.prefix(priorTurnCharLimit - 1))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > priorTurnCharLimit / 2 {
            cut = String(cut[..<space])
        }
        return cut + "…"
    }

    public func setMode(_ newMode: AgentMode) async {
        mode = newMode
        snapshot.mode = newMode
        await dispatcher.setMode(newMode)
        publishTelemetry()
    }

    public func setSpeedProfile(_ newProfile: SpeedProfile) async {
        speedProfile = newProfile
        await dispatcher.setSpeedProfile(newProfile)
    }

    public func setCursorSpeed(_ speed: CursorSpeed?) async {
        await dispatcher.setCursorSpeed(speed)
    }

    // MARK: - User Instructions (Text & Voice)

    /// Submits a user instruction in the current session (shared by text input and voice transcripts).
    @discardableResult
    public func submitUserInstruction(_ text: String) async -> TelemetrySnapshot {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return snapshot }

        // If a previous turn is still winding down, cancel and wait so `sendTurn` never overlaps.
        await cancelActiveTurnOnly()

        // Suppress ambient `.speechStarted` barge-in briefly when voice is active so keyboard/room noise
        // does not cancel a freshly submitted typed prompt.
        if let voiceController, await voiceController.isActive {
            typedBargeInSuppressUntil = ContinuousClock.now.advanced(by: .milliseconds(Self.typedBargeInSuppressWindowMs))
        } else {
            typedBargeInSuppressUntil = nil
        }

        let myGen = turnGeneration
        let task = Task { [weak self] () -> TelemetrySnapshot in
            guard let self else { return TelemetrySnapshot() }
            return await self.executeInstructionLoop(trimmed, generation: myGen)
        }
        activeTurnTask = task
        let result = await task.value
        if turnGeneration == myGen {
            activeTurnTask = nil
        }
        return result
    }

    /// Waits for any currently running instruction turn (e.g. triggered by a voice transcript) to finish.
    public func waitForActiveTurn() async {
        if let task = activeTurnTask {
            _ = await task.value
        }
    }

    // MARK: - Live Interruption

    public func handleInterrupt(_ event: InterruptEvent) async {
        switch event {
        case .humanTakeover:
            isPausedByHuman = true
            turnGeneration &+= 1
            dispatcher.signalCancelImmediately()
            await dispatcher.cancelActiveBatch()
            await backend?.cancelTurn()
            snapshot.phase = .pausedByHuman
            snapshot.statusText = Self.pausedByHumanStatus
            snapshot.pausedReason = "human_takeover"
            snapshot.activeConfirmation = nil
            publishTelemetry()

        case .hardKillSwitch:
            isPausedByHuman = false
            turnGeneration &+= 1
            dispatcher.signalCancelImmediately()
            await dispatcher.cancelActiveBatch()
            await backend?.cancelTurn()
            await dispatcher.clearOverlays()
            if let voiceController, await voiceController.isActive {
                await voiceController.stop()
            }
            snapshot.phase = .idle
            snapshot.statusText = "Aborted"
            snapshot.pausedReason = nil
            snapshot.activeConfirmation = nil
            publishTelemetry()
        }
    }

    /// Clears `.pausedByHuman` so the session can continue accepting instructions.
    public func resume() async {
        isPausedByHuman = false
        await dispatcher.resetCancellation()
        interruptMonitor?.reset()
        if snapshot.phase == .pausedByHuman {
            snapshot.phase = .idle
            snapshot.statusText = "Ready"
            snapshot.pausedReason = nil
            publishTelemetry()
        }
    }

    /// Explicit HUD confirmation response.
    public func resolveConfirmation(approved: Bool) async {
        await dispatcher.resolveConfirmation(approved: approved)
    }

    // MARK: - Voice Barge-In & Confirmation

    public func handleVoiceEvent(_ event: VoiceEvent) async {
        switch event {
        case .audioLevel:
            break

        case .speechEnded:
            speculativeTracker.reset()
            // Fallback: submit the buffered utterance if no final transcript arrived.
            if snapshot.phase != .awaitingConfirmation, let pending = pendingVoiceTranscript {
                pendingVoiceTranscript = nil
                launchVoiceInstruction(pending)
            }

        case .speechStarted:
            if let until = typedBargeInSuppressUntil, ContinuousClock.now < until, activeTurnTask != nil {
                return
            }
            typedBargeInSuppressUntil = nil
            speculativeTracker.reset()
            if activeTurnTask != nil, isAgentBusyPhase(snapshot.phase) {
                turnGeneration &+= 1
                dispatcher.signalCancelImmediately()
                await dispatcher.cancelActiveBatch()
                await backend?.cancelTurn()
            }
            if snapshot.phase != .awaitingConfirmation {
                snapshot.phase = .listening
                snapshot.statusText = "Listening…"
                publishTelemetry()
            }

        case .partialTranscript(let text, _):
            // Never submit mid-utterance; just remember the latest partial and speculatively
            // pre-focus a recognized leading app while the user is still speaking.
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                pendingVoiceTranscript = trimmed
                if mode == .act, snapshot.phase != .awaitingConfirmation,
                   let appName = speculativeTracker.nextAppToPreFocus(from: trimmed) {
                    let dispatcher = self.dispatcher
                    Task {
                        _ = await dispatcher.focusAppLocally(appName)
                    }
                }
            }

        case .finalTranscript(let text):
            speculativeTracker.reset()
            await handleTranscript(text, isFinal: true)

        case .error(let message):
            snapshot.statusText = "Voice error: \(message)"
            publishTelemetry()
        }
    }

    private func handleTranscript(_ rawText: String, isFinal: Bool) async {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if snapshot.phase == .awaitingConfirmation {
            pendingVoiceTranscript = nil
            if let intent = VoiceConfirmationMatcher.match(trimmed) {
                await dispatcher.resolveConfirmation(approved: intent == .approve)
            }
            return
        }

        pendingVoiceTranscript = nil
        launchVoiceInstruction(trimmed)
    }

    private func launchVoiceInstruction(_ text: String) {
        // Cancel any in-flight turn immediately and launch the new instruction asynchronously
        // so the voice event stream remains responsive to subsequent barge-ins.
        turnGeneration &+= 1
        dispatcher.signalCancelImmediately()
        let previousTask = activeTurnTask
        let myGen = turnGeneration
        let task = Task { [weak self] () -> TelemetrySnapshot in
            guard let self else { return TelemetrySnapshot() }
            if let previousTask {
                // Only interrupt the backend when a turn is actually running; idle sessions stay warm.
                await self.dispatcher.cancelActiveBatch()
                await self.backend?.cancelTurn()
                _ = await previousTask.value
            }
            let result = await self.executeInstructionLoop(text, generation: myGen)
            await self.clearActiveTurn(generation: myGen)
            return result
        }
        activeTurnTask = task
    }

    // MARK: - Core Turn Loop

    private func executeInstructionLoop(_ instruction: String, generation myGen: UInt64) async -> TelemetrySnapshot {
        guard let backend else {
            snapshot.phase = .error
            snapshot.statusText = "No backend configured"
            publishTelemetry()
            return snapshot
        }

        isPausedByHuman = false
        snapshot.pausedReason = nil
        await dispatcher.resetCancellation()

        snapshot.messages.append(ConversationMessage(role: .user, text: instruction))
        snapshot.streamingAssistantText = ""
        snapshot.lastSummary = nil
        snapshot.activeBubble = nil
        activeAssistantIndex = nil
        seenToolCallIDs.removeAll()
        saidThisTurn = false
        defer { finishAssistantMessage() }

        // 0. Direct fast-path for pure single-app open/focus commands (0ms LLM latency, silent completion).
        if mode == .act, let appName = SpeculativeIntentRouter.directFastPath(for: instruction) {
            let clock = ContinuousClock()
            let start = clock.now
            setPhase(.acting, status: "Opening \(appName)…")
            let focused = await dispatcher.focusAppLocally(appName)
            guard isCurrent(myGen) else { return snapshot }
            if focused {
                let elapsedMs = Self.elapsedMs(since: start, on: clock)
                snapshot.executionMs += elapsedMs
                snapshot.latencyMs += elapsedMs
                snapshot.lastSummary = "Focused \(appName)"
                snapshot.messages[ensureAssistantIndex()].steps.append("Focused \(appName)")
                finishAssistantMessage()
                await writeAuditEntry(
                    summary: "fast_path focus_app(\(appName))",
                    usage: TokenUsage(),
                    latencyMs: elapsedMs,
                    backend: backend
                )
                setPhase(.completed, status: "Done")
                return snapshot
            }
            // Local focus failed (app not found): fall through to the LLM seamlessly.
        }

        // 1. Initial observation pass (AX-first + conditional delta vision).
        setPhase(.observing, status: "Observing…")
        let initialObs = await dispatcher.observeForTurn(mode: .ax)
        guard isCurrent(myGen) else { return snapshot }

        var initialText = "User instruction: \(instruction)\n\nCurrent screen:\n\(initialObs.textSummary)"
        if let prior = pendingPriorTurns {
            pendingPriorTurns = nil
            initialText = prior + "\n\n" + initialText
        }
        var currentTurnInput = TurnInput(
            text: initialText,
            imageData: backend.capabilities.supportsImages ? initialObs.imageData : nil,
            toolResults: []
        )

        var recordedActions: [String] = []
        var finishedCleanly = false

        for _ in 0..<maxTurnsPerInstruction {
            guard isCurrent(myGen) else { return snapshot }

            setPhase(mode == .guide ? .guiding : .thinking, status: mode == .guide ? "Guiding…" : "Thinking…")

            let clock = ContinuousClock()
            let turnStart = clock.now
            let turnResult: TurnResult
            do {
                turnResult = try await backend.sendTurn(currentTurnInput) { [weak self] event in
                    guard let self else { return }
                    await self.handleAgentEvent(event, generation: myGen)
                }
            } catch {
                // Always drop ephemeral image bytes immediately.
                currentTurnInput.imageData = nil
                guard isCurrent(myGen) else { return snapshot }
                let fullError = error.localizedDescription
                snapshot.messages.append(ConversationMessage(role: .system, text: "Error: \(fullError)"))
                snapshot.phase = .error
                snapshot.statusText = Self.shortStatus("Error: \(fullError)")
                snapshot.activeBubble = AgentBubble(text: Self.shortStatus("Error: \(fullError)", limit: 140))
                publishTelemetry()
                return snapshot
            }

            // Ephemeral image bytes are dropped immediately after the turn completes.
            currentTurnInput.imageData = nil

            let measuredMs = Self.elapsedMs(since: turnStart, on: clock)
            let modelMs = max(turnResult.latencyMs, measuredMs)
            await recordTurnMetrics(usage: turnResult.usage, modelMs: modelMs, backend: backend)

            guard isCurrent(myGen) else { return snapshot }
            if turnResult.stopReason == .cancelled {
                return snapshot
            }

            // Only execute tool calls locally when the backend explicitly stopped for local tool execution (.toolUse).
            // MCP-driven CLI/ACP backends execute tools out-of-band and return .endTurn with toolCalls for telemetry.
            if turnResult.stopReason != .toolUse || turnResult.toolCalls.isEmpty {
                let summary = recordedActions.isEmpty ? "Completed instruction: \(instruction)" : recordedActions.joined(separator: "; ")
                await writeAuditEntry(summary: summary, usage: turnResult.usage, latencyMs: modelMs, backend: backend)
                snapshot.lastSummary = snapshot.lastSummary ?? summary

                // If the model replied conversationally (no mutating actions) or asked a question
                // without calling desktop_say, surface its reply as a floating bubble automatically.
                let replyText = activeAssistantIndex
                    .map { snapshot.messages[$0].text.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let didMutatingAction = !recordedActions.isEmpty || turnResult.toolCalls.contains { call in
                    call.name.contains("desktop_act_batch") || call.name.contains("desktop_annotate")
                }
                if !saidThisTurn, !replyText.isEmpty, (!didMutatingAction || replyText.hasSuffix("?")) {
                    let readMs = min(10_000, max(5_000, replyText.count * 45))
                    snapshot.activeBubble = AgentBubble(text: replyText, durationMs: readMs)
                }

                finishAssistantMessage()
                setPhase(.completed, status: "Done")
                finishedCleanly = true
                break
            }

            // Execute every tool call in order through the unified dispatcher.
            var toolResults: [ToolResult] = []
            var nextImageData: Data?
            var doneSummary: String?

            for call in turnResult.toolCalls {
                guard isCurrent(myGen) else { return snapshot }

                let decoded: DesktopToolCall
                do {
                    decoded = try DesktopToolRegistry.decode(name: call.name, argumentsJSON: call.argumentsJSON)
                } catch {
                    toolResults.append(ToolResult(toolCallID: call.id, content: "Invalid tool arguments: \(error)", isError: true))
                    continue
                }

                updatePhaseForTool(decoded)
                let output = await dispatcher.executeTool(decoded)
                guard isCurrent(myGen) else { return snapshot }

                recordedActions.append(Self.summarizeToolCall(decoded, isError: output.isError))

                var textParts: [String] = []
                for block in output.content {
                    switch block {
                    case .text(let t):
                        textParts.append(t)
                    case .image(let base64, _):
                        if nextImageData == nil, let decodedBytes = Data(base64Encoded: base64) {
                            nextImageData = decodedBytes
                        }
                    }
                }
                let resultText = textParts.joined(separator: "\n")
                toolResults.append(ToolResult(toolCallID: call.id, content: resultText, isError: output.isError))

                if case .done(let req) = decoded {
                    doneSummary = req.summary
                }
            }

            let turnSummary = recordedActions.joined(separator: "; ")
            await writeAuditEntry(summary: doneSummary ?? turnSummary, usage: turnResult.usage, latencyMs: modelMs, backend: backend)

            if let doneSummary {
                snapshot.lastSummary = doneSummary
                appendAssistantTextIfEmpty(doneSummary)
                finishAssistantMessage()
                setPhase(.completed, status: "Done")
                finishedCleanly = true
                break
            }

            currentTurnInput = TurnInput(
                text: "",
                imageData: backend.capabilities.supportsImages ? nextImageData : nil,
                toolResults: toolResults
            )
            nextImageData = nil
        }

        if !finishedCleanly, isCurrent(myGen) {
            setPhase(.completed, status: "Turn limit reached")
        }
        return snapshot
    }

    // MARK: - Internal Helpers

    private func installDispatcherHooks() async {
        await dispatcher.setHooks(DispatcherHooks(
            onObservation: { [weak self] obs, elapsedMs in
                guard let self else { return }
                await self.handleDispatcherObservation(obs, elapsedMs: elapsedMs)
            },
            onSafetyVerdict: { [weak self] verdict in
                guard let self else { return }
                await self.handleDispatcherSafetyVerdict(verdict)
            },
            onConfirmationStateChanged: { [weak self] pending in
                guard let self else { return }
                await self.handleDispatcherConfirmation(pending)
            },
            onBatchCompleted: { [weak self] result, elapsedMs in
                guard let self else { return }
                await self.handleDispatcherBatchResult(result, elapsedMs: elapsedMs)
            },
            onDone: { [weak self] summary in
                guard let self else { return }
                await self.handleDispatcherDone(summary)
            },
            onSay: { [weak self] request in
                guard let self else { return }
                await self.handleDispatcherSay(request)
            }
        ))
    }

    private func handleDispatcherObservation(_ obs: Observation, elapsedMs: Int) async {
        snapshot.perceptionMs += elapsedMs
        snapshot.latencyMs += elapsedMs
        if let router = backend as? HybridSplitRouter {
            await router.reportObservation(interactiveCount: obs.interactiveCount)
        }
        publishTelemetry()
    }

    private func handleDispatcherSafetyVerdict(_ verdict: SafetyVerdict) async {
        if let router = backend as? HybridSplitRouter {
            await router.reportSafetyVerdict(verdict)
        }
    }

    private func handleDispatcherConfirmation(_ pending: PendingConfirmation?) {
        if let pending {
            if snapshot.phase != .awaitingConfirmation {
                phaseBeforeConfirmation = snapshot.phase
            }
            snapshot.activeConfirmation = pending
            snapshot.phase = .awaitingConfirmation
            snapshot.statusText = "Needs confirmation"
            publishTelemetry()
        } else {
            snapshot.activeConfirmation = nil
            if snapshot.phase == .awaitingConfirmation {
                snapshot.phase = phaseBeforeConfirmation
                publishTelemetry()
            }
        }
    }

    private func handleDispatcherBatchResult(_ result: ActionBatchResult, elapsedMs: Int) async {
        snapshot.executionMs += elapsedMs
        snapshot.latencyMs += elapsedMs
        if snapshot.phase == .acting, result.total > 0 {
            snapshot.statusText = "Acting · \(result.completed)/\(result.total)"
        }
        if let router = backend as? HybridSplitRouter {
            await router.reportBatchResult(result)
        }
        publishTelemetry()
    }

    private func handleDispatcherDone(_ summary: String) {
        snapshot.lastSummary = summary
    }

    private func handleDispatcherSay(_ request: SayRequest) {
        let text = request.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        saidThisTurn = true
        snapshot.activeBubble = AgentBubble(text: text, durationMs: request.durationMs ?? 4500)
        publishTelemetry()
    }

    private func handleAgentEvent(_ event: AgentEvent, generation myGen: UInt64) {
        guard isCurrent(myGen) else { return }
        switch event {
        case .textDelta(let delta):
            guard !delta.isEmpty else { return }
            appendAssistantText(delta)
            publishTelemetry()
        case .status(let text):
            snapshot.statusText = Self.shortStatus(text)
            publishTelemetry()
        case .error(let msg):
            snapshot.messages.append(ConversationMessage(role: .system, text: "Error: \(msg)"))
            snapshot.statusText = Self.shortStatus("Error: \(msg)")
            snapshot.activeBubble = AgentBubble(text: Self.shortStatus("Error: \(msg)", limit: 140))
            publishTelemetry()
        case .toolCall(let id, let name, let argumentsJSON):
            guard seenToolCallIDs.insert(id).inserted else { return }
            let canonical = DesktopToolRegistry.toolNames.first { name == $0 || name.hasSuffix("__\($0)") } ?? name
            guard let decoded = try? DesktopToolRegistry.decode(name: canonical, argumentsJSON: argumentsJSON) else { return }
            let chips = Self.stepChips(for: decoded)
            guard !chips.isEmpty else { return }
            snapshot.messages[ensureAssistantIndex()].steps.append(contentsOf: chips)
            publishTelemetry()
        case .thinkingDelta, .usage:
            break
        }
    }

    // MARK: - Transcript helpers

    private func ensureAssistantIndex() -> Int {
        if let i = activeAssistantIndex, i < snapshot.messages.count { return i }
        snapshot.messages.append(ConversationMessage(role: .assistant, text: "", isStreaming: true))
        activeAssistantIndex = snapshot.messages.count - 1
        return snapshot.messages.count - 1
    }

    private func appendAssistantText(_ delta: String) {
        let i = ensureAssistantIndex()
        snapshot.messages[i].text += delta
        snapshot.messages[i].isStreaming = true
        snapshot.streamingAssistantText = snapshot.messages[i].text
    }

    private func appendAssistantTextIfEmpty(_ text: String) {
        let i = ensureAssistantIndex()
        if snapshot.messages[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshot.messages[i].text = text
        }
    }

    private func finishAssistantMessage() {
        if let i = activeAssistantIndex, i < snapshot.messages.count {
            let empty = snapshot.messages[i].text.isEmpty && snapshot.messages[i].steps.isEmpty
            if empty {
                snapshot.messages.remove(at: i)
            } else {
                snapshot.messages[i].isStreaming = false
            }
        }
        activeAssistantIndex = nil
        snapshot.streamingAssistantText = ""
        publishTelemetry()
    }

    private static func shortStatus(_ text: String, limit: Int = 60) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return oneLine.count <= limit ? oneLine : String(oneLine.prefix(limit - 1)) + "…"
    }

    static func stepChips(for call: DesktopToolCall) -> [String] {
        switch call {
        case .actBatch(let r):
            return r.steps.map { step in
                switch step {
                case .focusApp(let app, _): return "Focused \(app)"
                case .clickElement(let id, _, _, _): return "Clicked \(id)"
                case .clickXY(let x, let y, _, _, _): return "Clicked (\(Int(x)), \(Int(y)))"
                case .drag: return "Dragged"
                case .typeText: return "Typed text"
                case .hotkey(let keys, _): return "Pressed \(keys.joined(separator: "+"))"
                case .scroll: return "Scrolled"
                case .wait(let ms, _): return "Waited \(ms)ms"
                }
            }
        case .annotate: return ["Annotated screen"]
        case .clearAnnotations: return ["Cleared annotations"]
        case .observe: return ["Observed screen"]
        case .say, .requestConfirmation, .done: return []
        }
    }

    private func recordTurnMetrics(usage: TokenUsage, modelMs: Int, backend: any ModelBackend) async {
        snapshot.turnCount += 1
        snapshot.tokensIn += usage.input
        snapshot.tokensOut += usage.output
        snapshot.cachedTokensIn += usage.cachedInput
        snapshot.modelMs += modelMs
        snapshot.latencyMs += modelMs

        if let router = backend as? HybridSplitRouter {
            let split = await router.currentMetrics()
            snapshot.hybridSplitActive = true
            snapshot.system2CostUSD = split.system2CostUSD
            snapshot.system1CostUSD = split.system1CostUSD
            snapshot.system2LatencyMs = split.system2LatencyMs
            snapshot.system1LatencyMs = split.system1LatencyMs
            snapshot.costUSD = split.totalCostUSD
        } else {
            let tier = costTierOverride ?? backend.capabilities.costTier
            let turnCost = pricing.cost(model: modelName, usage: usage, tier: tier) ?? 0
            snapshot.costUSD += turnCost
        }
        publishTelemetry()
    }

    private func writeAuditEntry(summary: String, usage: TokenUsage, latencyMs: Int, backend: any ModelBackend) async {
        guard let auditLogger else { return }
        let tier = costTierOverride ?? backend.capabilities.costTier
        let turnCost: Double
        if let router = backend as? HybridSplitRouter {
            turnCost = await router.currentMetrics().totalCostUSD
        } else {
            turnCost = pricing.cost(model: modelName, usage: usage, tier: tier) ?? 0
        }
        let sanitized = summary.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = AuditEntry(
            sessionID: sessionID,
            actionSummary: sanitized.isEmpty ? "turn" : sanitized,
            backendID: backend.id,
            model: modelName,
            latencyMs: latencyMs,
            inputTokens: usage.input,
            outputTokens: usage.output,
            cachedInputTokens: usage.cachedInput,
            costUSD: turnCost
        )
        try? await auditLogger.log(entry)
    }

    /// No-op when no turn is running, so the warm backend session (and its context) is never killed.
    private func cancelActiveTurnOnly() async {
        guard let task = activeTurnTask else { return }
        turnGeneration &+= 1
        dispatcher.signalCancelImmediately()
        await dispatcher.cancelActiveBatch()
        await backend?.cancelTurn()
        _ = await task.value
        activeTurnTask = nil
    }

    private func clearActiveTurn(generation: UInt64) {
        if turnGeneration == generation { activeTurnTask = nil }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        generation == turnGeneration && !isPausedByHuman && !Task.isCancelled
    }

    private func isAgentBusyPhase(_ phase: OrchestratorPhase) -> Bool {
        switch phase {
        case .observing, .thinking, .acting, .guiding:
            return true
        case .idle, .listening, .awaitingConfirmation, .pausedByHuman, .completed, .error:
            return false
        }
    }

    private func updatePhaseForTool(_ call: DesktopToolCall) {
        switch call {
        case .observe:
            setPhase(.observing, status: "Observing…")
        case .actBatch(let r):
            setPhase(.acting, status: r.steps.isEmpty ? "Acting…" : "Acting · 0/\(r.steps.count)")
        case .annotate, .clearAnnotations:
            setPhase(mode == .guide ? .guiding : .acting, status: mode == .guide ? "Guiding…" : "Annotating…")
        case .requestConfirmation, .say:
            break
        case .done:
            setPhase(.completed, status: "Done")
        }
    }

    private func setPhase(_ phase: OrchestratorPhase, status: String) {
        snapshot.phase = phase
        snapshot.statusText = status
        publishTelemetry()
    }

    private func publishTelemetry() {
        telemetryContinuation.yield(snapshot)
    }

    private static func summarizeToolCall(_ call: DesktopToolCall, isError: Bool) -> String {
        let prefix = isError ? "[error] " : ""
        switch call {
        case .observe(let r):
            return "\(prefix)observe(\(r.mode.rawValue))"
        case .actBatch(let r):
            let names = r.steps.map(\.actionName).joined(separator: ",")
            return "\(prefix)act_batch[\(names)]"
        case .annotate(let r):
            return "\(prefix)annotate(\(r.items.count) items)"
        case .clearAnnotations:
            return "\(prefix)clear_annotations"
        case .requestConfirmation(let r):
            return "\(prefix)confirm(\(r.summary))"
        case .say(let r):
            return "\(prefix)say(\(r.message))"
        case .done(let r):
            return "\(prefix)done(\(r.summary))"
        }
    }

    private static func elapsedMs(since start: ContinuousClock.Instant, on clock: ContinuousClock) -> Int {
        let c = (clock.now - start).components
        let ms = Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}
