import Foundation
import FreefallCore
import Safety
import Perception
import Control
import Overlay
import MCP

/// Abstraction over `HybridPerceptionPipeline` so the dispatcher and orchestrator
/// can run against either the live pipeline or lightweight test fakes.
public protocol PerceptionProviding: Sendable {
    func observe(_ request: ObserveRequest, previous: PerceptionState?) async -> Observation
}

extension HybridPerceptionPipeline: PerceptionProviding {}

/// Closure-backed `PerceptionProviding` convenience for tests or custom adapters.
public struct ClosurePerceptionProvider: PerceptionProviding {
    private let handler: @Sendable (ObserveRequest, PerceptionState?) async -> Observation

    public init(_ handler: @escaping @Sendable (ObserveRequest, PerceptionState?) async -> Observation) {
        self.handler = handler
    }

    public func observe(_ request: ObserveRequest, previous: PerceptionState?) async -> Observation {
        await handler(request, previous)
    }
}

/// Thread-safe boolean flag polled synchronously by `InputExecutor` during batch execution.
final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isSet: Bool {
        lock.withLock { cancelled }
    }

    func set(_ value: Bool) {
        lock.withLock { cancelled = value }
    }
}

/// Callbacks emitted by `DesktopToolDispatcher` for orchestrator telemetry and split-router escalation.
public struct DispatcherHooks: Sendable {
    public var onObservation: (@Sendable (_ observation: Observation, _ elapsedMs: Int) async -> Void)?
    public var onSafetyVerdict: (@Sendable (_ verdict: SafetyVerdict) async -> Void)?
    public var onConfirmationStateChanged: (@Sendable (_ pending: PendingConfirmation?) async -> Void)?
    public var onBatchCompleted: (@Sendable (_ result: ActionBatchResult, _ elapsedMs: Int) async -> Void)?
    public var onDone: (@Sendable (_ summary: String) async -> Void)?
    public var onSay: (@Sendable (_ request: SayRequest) async -> Void)?

    public init(
        onObservation: (@Sendable (_ observation: Observation, _ elapsedMs: Int) async -> Void)? = nil,
        onSafetyVerdict: (@Sendable (_ verdict: SafetyVerdict) async -> Void)? = nil,
        onConfirmationStateChanged: (@Sendable (_ pending: PendingConfirmation?) async -> Void)? = nil,
        onBatchCompleted: (@Sendable (_ result: ActionBatchResult, _ elapsedMs: Int) async -> Void)? = nil,
        onDone: (@Sendable (_ summary: String) async -> Void)? = nil,
        onSay: (@Sendable (_ request: SayRequest) async -> Void)? = nil
    ) {
        self.onObservation = onObservation
        self.onSafetyVerdict = onSafetyVerdict
        self.onConfirmationStateChanged = onConfirmationStateChanged
        self.onBatchCompleted = onBatchCompleted
        self.onDone = onDone
        self.onSay = onSay
    }
}

/// Result of a single turn-level observation. `imageData` is ephemeral and must be dropped after sending.
public struct TurnObservation: Sendable {
    public var textSummary: String
    public var imageData: Data?
    public var observation: Observation
    public var elapsedMs: Int

    public init(textSummary: String, imageData: Data?, observation: Observation, elapsedMs: Int) {
        self.textSummary = textSummary
        self.imageData = imageData
        self.observation = observation
        self.elapsedMs = elapsedMs
    }
}

/// Unified desktop tool executor shared by in-process Direct API turns and `LocalMCPHTTPServer`.
///
/// Enforces:
/// - Guide Mode hard guardrail (rejects `desktop_act_batch` with zero input events).
/// - Safety Policy Gate (blocks forbidden steps; pauses at `ConfirmationGate` for risky steps).
/// - Speed Profile action chunking (`Careful`: 1/`human`, `Default`: 4/`fast`, `Fastest`: 6/`instant`).
/// - Privacy guarantee: raw image bytes are never retained in `lastObservation`.
public actor DesktopToolDispatcher: DesktopToolExecuting {
    public static let guideModeRejectionMessage =
        "Guide mode is active: use desktop_annotate only, do not move the cursor or press keys"

    private var perception: any PerceptionProviding
    private let inputExecutor: InputExecutor
    private let overlayStore: OverlayStore
    private var safetyEngine: SafetyPolicyEngine
    private let confirmationGate: ConfirmationGate
    private let confirmationCountdown: TimeInterval
    private let cancelFlag = AtomicCancelFlag()

    public private(set) var mode: AgentMode
    public private(set) var speedProfile: SpeedProfile
    public private(set) var cursorSpeedOverride: CursorSpeed?
    /// Most recent observation with `frame` stripped so raw image bytes are never retained across turns.
    public private(set) var lastObservation: Observation?
    public private(set) var lastBatchResult: ActionBatchResult?

    private var perceptionState: PerceptionState?
    private var elementDescriptors: [String: ElementDescriptor] = [:]
    private var focusedElementRole: String?
    private var focusedElementIsSecure: Bool = false
    private var hooks = DispatcherHooks()

    public init(
        perception: any PerceptionProviding,
        inputExecutor: InputExecutor,
        overlayStore: OverlayStore,
        safetyEngine: SafetyPolicyEngine,
        confirmationGate: ConfirmationGate = ConfirmationGate(),
        mode: AgentMode = .act,
        speedProfile: SpeedProfile = .default,
        cursorSpeedOverride: CursorSpeed? = nil,
        confirmationCountdown: TimeInterval = 3.0,
        hooks: DispatcherHooks = DispatcherHooks()
    ) {
        self.perception = perception
        self.inputExecutor = inputExecutor
        self.overlayStore = overlayStore
        self.safetyEngine = safetyEngine
        self.confirmationGate = confirmationGate
        self.mode = mode
        self.speedProfile = speedProfile
        self.cursorSpeedOverride = cursorSpeedOverride
        self.confirmationCountdown = confirmationCountdown
        self.hooks = hooks
    }

    // MARK: - Configuration & Control

    public func setMode(_ newMode: AgentMode) {
        mode = newMode
    }

    public func setSpeedProfile(_ newProfile: SpeedProfile) {
        speedProfile = newProfile
    }

    public func setCursorSpeed(_ speed: CursorSpeed?) {
        cursorSpeedOverride = speed
    }

    public func updatePerception(_ newPerception: any PerceptionProviding) {
        perception = newPerception
        perceptionState = nil
    }

    public func updateSafetyEngine(_ newSafetyEngine: SafetyPolicyEngine) {
        safetyEngine = newSafetyEngine
    }

    public func setHooks(_ newHooks: DispatcherHooks) {
        hooks = newHooks
    }

    /// Immediately signals any in-flight `InputExecutor` batch to abort and cancels any pending confirmation.
    public func cancelActiveBatch() async {
        cancelFlag.set(true)
        await confirmationGate.cancel()
    }

    /// Nonisolated fast-path cancel signal for interrupt handlers that cannot wait for actor scheduling.
    public nonisolated func signalCancelImmediately() {
        cancelFlag.set(true)
    }

    public func resetCancellation() {
        cancelFlag.set(false)
    }

    public func resolveConfirmation(approved: Bool) async {
        await confirmationGate.resolve(approved: approved)
    }

    public func clearOverlays() async {
        await MainActor.run {
            overlayStore.clear()
        }
    }

    /// Executes a single safe, reversible `focus_app` step locally without invoking the LLM
    /// (used for speculative pre-focus during partial voice transcripts and 0ms-LLM direct fast-path).
    /// Respects Guide Mode (returns `false` without posting any input).
    @discardableResult
    public func focusAppLocally(_ appName: String) async -> Bool {
        guard mode == .act else { return false }
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let verdict = safetyEngine.evaluate(
            step: .focusApp(bundleIDOrName: trimmed, assertion: nil),
            target: nil,
            app: currentAppContext()
        )
        if case .blocked = verdict.level {
            await hooks.onSafetyVerdict?(verdict)
            return false
        }
        guard let batch = try? ActionBatchRequest(steps: [.focusApp(bundleIDOrName: trimmed)], cursorSpeed: .instant) else {
            return false
        }
        let result = await inputExecutor.execute(batch, cursorSpeed: .instant, isCancelled: { false })
        return result.failedStep == nil
    }

    /// Runs an observation pass, updates `lastObservation` (with `frame` stripped),
    /// and returns ephemeral JPEG bytes if a frame was produced.
    public func observeForTurn(mode observeMode: ObserveMode = .ax, crop: Rect? = nil) async -> TurnObservation {
        let clock = ContinuousClock()
        let start = clock.now
        var obs = await perception.observe(ObserveRequest(mode: observeMode, crop: crop), previous: perceptionState)
        let elapsedMs = Self.elapsedMs(since: start, on: clock)

        // Extract image bytes transiently and immediately strip from retained state.
        let ephemeralJPEG = obs.frame?.jpegData
        obs.frame = nil
        perceptionState = obs.state
        lastObservation = obs
        parseAXMetadata(from: obs.axText)

        await hooks.onObservation?(obs, elapsedMs)
        let summary = Self.formatObservation(obs, hasImage: ephemeralJPEG != nil)
        return TurnObservation(textSummary: summary, imageData: ephemeralJPEG, observation: obs, elapsedMs: elapsedMs)
    }

    // MARK: - DesktopToolExecuting

    public func executeTool(_ call: DesktopToolCall) async -> DesktopToolOutput {
        switch call {
        case .observe(let request):
            return await handleObserve(request)
        case .actBatch(let request):
            return await handleActBatch(request)
        case .annotate(let request):
            return await handleAnnotate(request)
        case .clearAnnotations:
            await clearOverlays()
            return .text("Cleared overlay annotations.")
        case .requestConfirmation(let request):
            return await handleConfirmationTool(request)
        case .say(let request):
            await hooks.onSay?(request)
            return .text("Said: \(request.message)")
        case .done(let request):
            await hooks.onDone?(request.summary)
            return .text("Task completed: \(request.summary)")
        }
    }

    // MARK: - Tool Handlers

    private func handleObserve(_ request: ObserveRequest) async -> DesktopToolOutput {
        let result = await observeForTurn(mode: request.mode, crop: request.crop)
        var blocks: [DesktopToolContent] = [.text(result.textSummary)]
        if let jpeg = result.imageData, !jpeg.isEmpty {
            blocks.append(.jpeg(base64: jpeg.base64EncodedString()))
        }
        return DesktopToolOutput(content: blocks, isError: false)
    }

    private func handleActBatch(_ request: ActionBatchRequest) async -> DesktopToolOutput {
        // 1. Guide Mode hard guardrail: never post any input events.
        if mode == .guide {
            return .error(Self.guideModeRejectionMessage)
        }

        if cancelFlag.isSet {
            let aborted = ActionBatchResult(
                completed: 0,
                total: request.steps.count,
                failedStep: 0,
                message: "Interrupted before step 1/\(request.steps.count) finished. Completed 0/\(request.steps.count)."
            )
            lastBatchResult = aborted
            await hooks.onBatchCompleted?(aborted, 0)
            return .error(Self.formatBatchResult(aborted))
        }

        // 2. Speed Profile chunking & cursor speed enforcement.
        let maxSteps = speedProfile.maxStepsPerBatch
        let wasChunked = request.steps.count > maxSteps
        let effectiveSteps = wasChunked ? Array(request.steps.prefix(maxSteps)) : request.steps
        let effectiveSpeed: CursorSpeed = speedProfile == .careful
            ? .human
            : (request.cursorSpeed ?? cursorSpeedOverride ?? speedProfile.defaultCursorSpeed)

        // 3. Safety Policy Gate before executing any step.
        let appContext = currentAppContext()
        let descriptorsSnapshot = elementDescriptors
        let batchVerdict = await safetyEngine.evaluate(
            batch: effectiveSteps,
            resolver: { _, step in
                if case .clickElement(let id, _, _, _) = step {
                    return descriptorsSnapshot[id]
                }
                return nil
            },
            app: appContext
        )
        await hooks.onSafetyVerdict?(batchVerdict.overall)

        switch batchVerdict.overall.level {
        case .blocked(let reason):
            return .error("Safety policy blocked batch: \(reason)")
        case .confirm(let risk):
            let reasonsText = batchVerdict.overall.reasons.joined(separator: "; ")
            let stepSummary = effectiveSteps.indices.contains(batchVerdict.overall.stepIndex)
                ? effectiveSteps[batchVerdict.overall.stepIndex].actionName
                : "desktop_act_batch"
            let confRequest = ConfirmationRequest(
                summary: "Confirm \(stepSummary) in \(appContext.displayName)",
                risk: risk,
                details: reasonsText.isEmpty ? "Risky action requires confirmation." : reasonsText
            )
            let outcome = await requestUserConfirmation(confRequest)
            guard outcome == .approved else {
                return .error("Safety gate rejected batch (\(outcome)): \(confRequest.details)")
            }
        case .safe:
            break
        }

        if cancelFlag.isSet {
            let aborted = ActionBatchResult(
                completed: 0,
                total: request.steps.count,
                failedStep: 0,
                message: "Interrupted before execution started. Completed 0/\(request.steps.count)."
            )
            lastBatchResult = aborted
            await hooks.onBatchCompleted?(aborted, 0)
            return .error(Self.formatBatchResult(aborted))
        }

        // 4. Execute through InputExecutor.
        let batchToRun: ActionBatchRequest
        do {
            batchToRun = try ActionBatchRequest(steps: effectiveSteps, cursorSpeed: effectiveSpeed)
        } catch {
            return .error("Invalid action batch: \(error)")
        }

        let clock = ContinuousClock()
        let start = clock.now
        let flag = cancelFlag
        var result = await inputExecutor.execute(batchToRun, cursorSpeed: effectiveSpeed, isCancelled: { flag.isSet })
        let elapsedMs = Self.elapsedMs(since: start, on: clock)

        if wasChunked {
            result.total = request.steps.count
            result.message += " (chunked to \(maxSteps) step(s) for \(speedProfile.rawValue) speed profile)"
        }
        lastBatchResult = result
        await hooks.onBatchCompleted?(result, elapsedMs)

        let text = Self.formatBatchResult(result)
        return DesktopToolOutput(content: [.text(text)], isError: result.failedStep != nil)
    }

    private func handleAnnotate(_ request: AnnotateRequest) async -> DesktopToolOutput {
        let duration = request.durationMs.map { TimeInterval($0) / 1000.0 }
        let items = request.items
        _ = await MainActor.run {
            overlayStore.add(items, duration: duration)
        }
        return .text("Displayed \(items.count) overlay annotation(s).")
    }

    private func handleConfirmationTool(_ request: ConfirmationRequest) async -> DesktopToolOutput {
        let outcome = await requestUserConfirmation(request)
        if outcome == .approved {
            return .text("User approved: \(request.summary)")
        }
        return .error("User did not approve (\(outcome)): \(request.summary)")
    }

    private func requestUserConfirmation(_ request: ConfirmationRequest) async -> ConfirmationOutcome {
        let pending = PendingConfirmation(
            summary: request.summary,
            details: request.details,
            risk: request.risk,
            countdown: confirmationCountdown
        )
        await hooks.onConfirmationStateChanged?(pending)
        let outcome = await confirmationGate.request(request, countdown: confirmationCountdown)
        await hooks.onConfirmationStateChanged?(nil)
        return outcome
    }

    // MARK: - Helpers

    private func currentAppContext() -> AppContext {
        AppContext(
            bundleID: lastObservation?.bundleID,
            appName: lastObservation?.appName,
            windowTitle: lastObservation?.windowTitle,
            focusedElementRole: focusedElementRole,
            focusedElementIsSecure: focusedElementIsSecure
        )
    }

    /// Parses rendered AX lines (`e12 button "Delete" (x,y,w,h) [focused]`) into `ElementDescriptor`s
    /// so `SafetyPolicyEngine` can inspect clicked targets and focused secure fields.
    private func parseAXMetadata(from axText: String) {
        elementDescriptors.removeAll(keepingCapacity: true)
        focusedElementRole = nil
        focusedElementIsSecure = false

        for rawLine in axText.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let tokens = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard tokens.count >= 2 else { continue }
            let id = String(tokens[0])
            let shortRole = String(tokens[1])
            let axRole = shortRole.hasPrefix("AX") ? shortRole : "AX" + shortRole
            let rest = tokens.count == 3 ? String(tokens[2]) : ""

            let title = Self.extractQuotedTitle(from: rest)
            let isFocused = rest.contains("[focused]")
            let isSecure = axRole.lowercased() == "axsecuretextfield" || rest.contains("[secure]")
            let subrole = isSecure ? "AXSecureTextField" : nil

            elementDescriptors[id] = ElementDescriptor(id: id, role: axRole, title: title, subrole: subrole)
            if isFocused {
                focusedElementRole = axRole
                focusedElementIsSecure = isSecure
            }
        }
    }

    private static func extractQuotedTitle(from text: String) -> String? {
        guard let firstQuote = text.firstIndex(of: "\"") else { return nil }
        // Ensure the quote is not part of `value="..."` before any label.
        let prefix = text[..<firstQuote].trimmingCharacters(in: .whitespaces)
        if prefix.hasSuffix("value=") { return nil }
        let afterFirst = text.index(after: firstQuote)
        guard let secondQuote = text[afterFirst...].firstIndex(of: "\"") else { return nil }
        return String(text[afterFirst..<secondQuote])
    }

    private static func formatObservation(_ obs: Observation, hasImage: Bool) -> String {
        if obs.redacted {
            return "App: \(obs.appName ?? obs.bundleID ?? "unknown") [REDACTED: privacy blocklist]"
        }
        var lines: [String] = []
        let appDesc = [obs.appName, obs.bundleID.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        lines.append("App: \(appDesc.isEmpty ? "unknown" : appDesc)")
        if let title = obs.windowTitle, !title.isEmpty {
            lines.append("Window: \(title)")
        }
        lines.append("Interactive AX nodes: \(obs.interactiveCount)\(obs.usedCanvasFallback ? " [canvas fallback]" : "")\(hasImage ? " [image attached]" : "")")
        if !obs.axText.isEmpty {
            lines.append("AX Tree:\n\(obs.axText)")
        }
        if !obs.marks.isEmpty {
            let markLines = obs.marks.map { m in
                "\(m.id) \"\(m.text)\" center=(\(Int(m.center.x.rounded())),\(Int(m.center.y.rounded())))"
            }
            lines.append("Set-of-Marks:\n" + markLines.joined(separator: "\n"))
        }
        if !obs.warnings.isEmpty {
            lines.append("Warnings: " + obs.warnings.joined(separator: "; "))
        }
        return lines.joined(separator: "\n")
    }

    private static func formatBatchResult(_ result: ActionBatchResult) -> String {
        let status = result.failedStep == nil ? "ok" : "failed"
        return "act_batch \(status) (completed: \(result.completed)/\(result.total)): \(result.message)"
    }

    private static func elapsedMs(since start: ContinuousClock.Instant, on clock: ContinuousClock) -> Int {
        let c = (clock.now - start).components
        let ms = Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}
