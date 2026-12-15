import Foundation
import Observation
import FreefallCore

public enum HUDPhase: String, Sendable, CaseIterable, Equatable {
    case idle, listening, observing, thinking, acting
    case awaitingConfirmation, pausedByHuman, guiding, completed, error

    /// Default user-visible status line for the phase.
    public var defaultStatus: String {
        switch self {
        case .idle: return "Ready"
        case .listening: return "Listening…"
        case .observing: return "Observing the screen…"
        case .thinking: return "Thinking…"
        case .acting: return "Acting…"
        case .awaitingConfirmation: return "Waiting for your confirmation"
        case .pausedByHuman: return "Paused"
        case .guiding: return "Guiding"
        case .completed: return "Done"
        case .error: return "Something went wrong"
        }
    }

    /// True while an agent session is in flight (Stop is meaningful).
    public var isSessionActive: Bool {
        switch self {
        case .idle, .completed, .error: return false
        default: return true
        }
    }
}

public enum HUDCostTier: String, Sendable, Equatable {
    case free, subscription, metered

    public var badge: String {
        switch self {
        case .free: return "Local $0"
        case .subscription: return "Sub $0"
        case .metered: return "API"
        }
    }
}

public struct HUDBackendChoice: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var costTier: HUDCostTier
    /// Honest trade-off note surfaced for CLI/ACP harness backends (SPEC 5.5).
    public var latencyNote: String?
    public init(id: String, name: String, costTier: HUDCostTier, latencyNote: String? = nil) {
        self.id = id; self.name = name; self.costTier = costTier; self.latencyNote = latencyNote
    }

    /// CLI/ACP harnesses reuse an existing subscription ($0 extra API cost) but carry
    /// harness prompt overhead and slightly higher per-turn latency than direct APIs.
    public static let harnessLatencyNote = "Reuses subscription · slightly higher latency than Direct API"

    public static func friendlyName(for config: BackendConfig) -> String {
        switch config.id {
        case "claude-cli": return "Claude"
        case "agy-acp", "agy-cli": return "Antigravity"
        case "ollama-local": return "Local AI"
        case "direct-api": return "Direct API"
        default:
            if config.kind == .local && config.name == "Ollama (Local)" {
                return "Local AI"
            }
            return config.name
        }
    }

    public static func choices(from settings: FreefallSettings) -> [HUDBackendChoice] {
        settings.backends.map { config in
            let tier: HUDCostTier
            var note: String?
            switch config.kind {
            case .local: tier = .free
            case .directAPI: tier = .metered
            case .agyACP, .claudeCLI, .agyCLI, .acp:
                tier = .subscription
                note = harnessLatencyNote
            }
            return HUDBackendChoice(
                id: config.id,
                name: friendlyName(for: config),
                costTier: tier,
                latencyNote: note
            )
        }
    }
}

public struct HUDConfirmation: Sendable, Equatable {
    public var summary: String
    public var risk: ConfirmationRisk
    public var details: String
    /// Seconds left in the confirmation window, if one is running.
    public var countdown: Int?
    public init(summary: String, risk: ConfirmationRisk, details: String, countdown: Int? = nil) {
        self.summary = summary; self.risk = risk; self.details = details; self.countdown = countdown
    }
}

public enum HUDMessageRole: String, Sendable, Equatable, Codable {
    case user
    case assistant
    case system
}

public struct HUDMessage: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var role: HUDMessageRole
    public var text: String
    public var steps: [String]
    public var isStreaming: Bool
    public var timestamp: Date

    public init(
        id: UUID = UUID(),
        role: HUDMessageRole,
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

public enum HUDBubbleStyle: String, Sendable, Equatable {
    case success
    case info
    case error
}

public struct HUDBubble: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var text: String
    public var durationMs: Int
    public var style: HUDBubbleStyle

    public init(
        id: UUID = UUID(),
        text: String,
        durationMs: Int = 4_000,
        style: HUDBubbleStyle = .success
    ) {
        self.id = id
        self.text = text
        self.durationMs = durationMs
        self.style = style
    }
}

@MainActor
@Observable
public final class HUDState {
    public static let pausedBannerText = "Paused — you have control"
    /// Synthetic backend id representing the Hybrid System 2 / System 1 split.
    public static let hybridSplitID = "hybrid-split"
    public static let hybridSplitName = "Hybrid S2/S1"
    public static let audioLevelThrottleInterval: Duration = .milliseconds(55)
    public static let maxAudioLevelSamples = 24
    public static let typedSubmitGraceDuration: Duration = .milliseconds(1_500)
    public static let defaultQuickSuggestions: [String] = [
        "Open Safari",
        "Summarize this page",
        "Guide me through…"
    ]

    public private(set) var phase: HUDPhase = .idle
    public var statusText: String = HUDPhase.idle.defaultStatus
    public var inputText: String = ""
    public private(set) var mode: AgentMode = .act
    public var activeBackendName: String = "No model"
    public var costUSD: Double = 0
    public var latencyMs: Int = 0
    public var tokensIn: Int = 0
    public var tokensOut: Int = 0
    public var micActive: Bool = false
    public var audioLevels: [Float] = []
    public var partialTranscript: String = ""
    /// True while a finalized voice transcript is lingering briefly so the user can read it.
    public var isTranscriptLingering: Bool = false
    public var pausedBanner: String?
    public private(set) var confirmation: HUDConfirmation?
    public var backendChoices: [HUDBackendChoice] = []
    public private(set) var activeBackendID: String?
    public var speedProfile: SpeedProfile = .default
    /// True when the settings have a hybrid split configured, so the model menu offers it.
    public var hybridSplitAvailable: Bool = false
    /// True while the session routes through the hybrid System 2 / System 1 split.
    public var hybridSplitActive: Bool = false
    /// Incremented whenever the input field should grab focus (HUD shown).
    public private(set) var focusToken: Int = 0
    /// Conversation transcript shown in the separate floating Comms panel.
    public var messages: [HUDMessage] = []
    /// True while the floating Comms transcript panel is visible.
    public var isCommsVisible: Bool = false
    /// True when new assistant output arrived while the Comms panel was hidden.
    public var hasUnreadComms: Bool = false
    /// Active Skydive-style floating speech bubble shown below the HUD pill.
    public private(set) var activeBubble: HUDBubble?
    /// True when Accessibility permission is not yet granted so the pill shows a calm inline prompt.
    public var needsAccessibilityPermission: Bool = false
    /// Toggles the quiet quick-start suggestion chips when the pill is idle and empty.
    public var showQuickSuggestions: Bool = true
    /// Quick-start suggestions shown on a fresh idle pill.
    public var quickSuggestions: [String] = HUDState.defaultQuickSuggestions

    @ObservationIgnored private var lastAudioLevelPublish: ContinuousClock.Instant?
    @ObservationIgnored private var typedSubmitGraceUntil: ContinuousClock.Instant?

    @ObservationIgnored public var onSubmit: (@MainActor (String) -> Void)?
    @ObservationIgnored public var onStop: (@MainActor () -> Void)?
    @ObservationIgnored public var onModeChange: (@MainActor (AgentMode) -> Void)?
    @ObservationIgnored public var onResume: (@MainActor () -> Void)?
    @ObservationIgnored public var onBackendSelect: (@MainActor (String) -> Void)?
    @ObservationIgnored public var onConfirm: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onSpeedProfileChange: (@MainActor (SpeedProfile) -> Void)?
    @ObservationIgnored public var onToggleMic: (@MainActor () -> Void)?
    @ObservationIgnored public var onOpenSettings: (@MainActor () -> Void)?
    @ObservationIgnored public var onOpenPermissions: (@MainActor () -> Void)?
    @ObservationIgnored public var onToggleComms: (@MainActor () -> Void)?
    @ObservationIgnored public var onClearComms: (@MainActor () -> Void)?
    @ObservationIgnored public var onDismissBubble: (@MainActor () -> Void)?

    public init() {}

    public var isSessionActive: Bool { phase.isSessionActive }
    public var hasUsageActivity: Bool { costUSD > 0 || latencyMs > 0 }

    /// "$0.0123 · 842 ms"
    public var costText: String { String(format: "$%.4f", costUSD) }
    public var latencyText: String { "\(latencyMs) ms" }
    public var costLatencyText: String { "\(costText) · \(latencyText)" }

    // MARK: transitions

    public func setPhase(_ newPhase: HUDPhase, status: String? = nil) {
        phase = newPhase
        statusText = status ?? newPhase.defaultStatus
        if newPhase != .pausedByHuman { pausedBanner = nil }
        if newPhase != .awaitingConfirmation { confirmation = nil }
    }

    public func setMode(_ newMode: AgentMode) {
        guard newMode != mode else { return }
        mode = newMode
        onModeChange?(newMode)
    }

    /// Sets the mode without firing `onModeChange` (for syncing from settings).
    public func syncMode(_ newMode: AgentMode) { mode = newMode }

    public func setActiveBackend(id: String) {
        activeBackendID = id
        if let choice = backendChoices.first(where: { $0.id == id }) { activeBackendName = choice.name }
    }

    public func selectBackend(id: String) {
        if id == Self.hybridSplitID {
            hybridSplitActive = true
            activeBackendID = nil
            activeBackendName = Self.hybridSplitName
        } else {
            hybridSplitActive = false
            setActiveBackend(id: id)
        }
        onBackendSelect?(id)
    }

    /// Picks a speed profile and notifies `onSpeedProfileChange`. No-op when unchanged.
    public func setSpeedProfile(_ profile: SpeedProfile) {
        guard profile != speedProfile else { return }
        speedProfile = profile
        onSpeedProfileChange?(profile)
    }

    /// Sets the speed profile without firing `onSpeedProfileChange` (syncing from settings).
    public func syncSpeedProfile(_ profile: SpeedProfile) { speedProfile = profile }

    /// Sets whether the model menu should offer the hybrid split (from settings).
    public func setHybridSplitAvailable(_ available: Bool) { hybridSplitAvailable = available }

    /// Sets the split state without firing callbacks (syncing from the orchestrator).
    public func syncHybridSplit(active: Bool) { hybridSplitActive = active }

    /// Asks the voice pipeline to start/stop listening.
    public func toggleMic() { onToggleMic?() }

    /// Asks the app to open the Settings window.
    public func openSettings() { onOpenSettings?() }

    /// Asks the app to open Accessibility permission settings.
    public func openPermissions() { onOpenPermissions?() }

    /// Applies a quick-start suggestion chip. Incomplete prompts ending with "…" prefill the input
    /// and focus it; complete prompts submit immediately.
    public func applySuggestion(_ suggestion: String) {
        let trimmed = suggestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.hasSuffix("…") {
            let prefix = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            inputText = prefix.isEmpty ? "" : "\(prefix) "
            requestFocus()
        } else {
            inputText = trimmed
            submit()
        }
    }

    public func updateUsage(costUSD: Double? = nil, latencyMs: Int? = nil, tokensIn: Int? = nil, tokensOut: Int? = nil) {
        if let costUSD { self.costUSD = costUSD }
        if let latencyMs { self.latencyMs = latencyMs }
        if let tokensIn { self.tokensIn = tokensIn }
        if let tokensOut { self.tokensOut = tokensOut }
    }

    /// Sends the trimmed input text to `onSubmit`, clears the field and any lingering voice
    /// transcript, and opens a 1.5s typed-submit grace window so ambient mic noise cannot swallow it.
    @discardableResult
    public func submit(now: ContinuousClock.Instant = ContinuousClock.now) -> Bool {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        inputText = ""
        partialTranscript = ""
        isTranscriptLingering = false
        markTypedSubmit(now: now)
        onSubmit?(text)
        return true
    }

    /// Marks the start of the 1.5s typed-submit grace window so ambient voice events are ignored.
    public func markTypedSubmit(now: ContinuousClock.Instant = ContinuousClock.now) {
        typedSubmitGraceUntil = now + Self.typedSubmitGraceDuration
    }

    /// True while within 1.5s of a typed prompt submission.
    public func isInTypedSubmitGraceWindow(now: ContinuousClock.Instant = ContinuousClock.now) -> Bool {
        guard let until = typedSubmitGraceUntil else { return false }
        return now < until
    }

    public func stop() { onStop?() }

    /// The human grabbed the mouse.
    public func pauseForHuman() {
        setPhase(.pausedByHuman, status: "Paused")
        pausedBanner = Self.pausedBannerText
    }

    public func resume() {
        pausedBanner = nil
        setPhase(.observing)
        onResume?()
    }

    public func requestConfirmation(_ request: HUDConfirmation) {
        setPhase(.awaitingConfirmation)
        confirmation = request
    }

    public func confirm(_ accepted: Bool) {
        confirmation = nil
        setPhase(accepted ? .acting : .idle)
        onConfirm?(accepted)
    }

    /// Back to a clean idle HUD (kill switch, session end). Keeps backend, mode and usage totals.
    public func resetToIdle(status: String? = nil) {
        confirmation = nil
        pausedBanner = nil
        micActive = false
        audioLevels = []
        lastAudioLevelPublish = nil
        partialTranscript = ""
        isTranscriptLingering = false
        typedSubmitGraceUntil = nil
        setPhase(.idle, status: status)
    }

    /// Appends a mic level sample (capped at 24), throttled to at least 55ms between publishes
    /// so idle/listening SwiftUI waveform redraws stay low-CPU. Returns true when published.
    @discardableResult
    public func updateAudioLevel(
        _ level: Float,
        now: ContinuousClock.Instant = ContinuousClock.now
    ) -> Bool {
        if let last = lastAudioLevelPublish, last.duration(to: now) < Self.audioLevelThrottleInterval {
            return false
        }
        lastAudioLevelPublish = now
        var levels = audioLevels
        levels.append(level)
        if levels.count > Self.maxAudioLevelSamples {
            levels.removeFirst(levels.count - Self.maxAudioLevelSamples)
        }
        audioLevels = levels
        return true
    }

    // MARK: speech bubble

    /// Shows a floating speech bubble below the HUD pill. Empty text is ignored.
    public func showBubble(_ bubble: HUDBubble) {
        let trimmed = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeBubble = HUDBubble(
            id: bubble.id,
            text: trimmed,
            durationMs: max(bubble.durationMs, 0),
            style: bubble.style
        )
    }

    /// Dismisses the active speech bubble and notifies `onDismissBubble`.
    public func dismissBubble() {
        guard activeBubble != nil else { return }
        activeBubble = nil
        onDismissBubble?()
    }

    public func requestFocus() { focusToken += 1 }

    // MARK: comms transcript

    /// Most recent assistant reply in the transcript, if any.
    public var lastAssistantMessage: HUDMessage? {
        messages.last { $0.role == .assistant }
    }

    /// Appends a message to the Comms transcript and marks unread when the panel is hidden.
    public func appendMessage(_ message: HUDMessage) {
        messages.append(message)
        if !isCommsVisible && message.role == .assistant {
            hasUnreadComms = true
        }
    }

    /// Replaces the transcript (e.g., syncing streaming turns from the orchestrator).
    public func syncMessages(_ newMessages: [HUDMessage]) {
        let previousLastAssistant = messages.last { $0.role == .assistant }
        messages = newMessages
        if newMessages.isEmpty {
            hasUnreadComms = false
        } else if !isCommsVisible,
                  let latestAssistant = newMessages.last(where: { $0.role == .assistant }),
                  latestAssistant != previousLastAssistant {
            hasUnreadComms = true
        }
    }

    /// Updates Comms visibility state without invoking `onToggleComms`.
    public func setCommsVisible(_ visible: Bool) {
        isCommsVisible = visible
        if visible { hasUnreadComms = false }
    }

    /// Toggles the Comms transcript panel and notifies `onToggleComms`.
    public func toggleComms() {
        setCommsVisible(!isCommsVisible)
        onToggleComms?()
    }

    /// Clears all transcript messages and notifies `onClearComms`.
    public func clearComms() {
        messages = []
        hasUnreadComms = false
        onClearComms?()
    }
}
