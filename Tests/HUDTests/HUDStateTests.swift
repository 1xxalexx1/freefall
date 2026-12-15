import Testing
import FreefallCore
@testable import HUD

@MainActor
struct HUDStateTests {
    @Test func startsIdle() {
        let s = HUDState()
        #expect(s.phase == .idle)
        #expect(s.statusText == "Ready")
        #expect(!s.isSessionActive)
        #expect(s.costLatencyText == "$0.0000 · 0 ms")
    }

    @Test func submitTrimsClearsAndCalls() {
        let s = HUDState()
        var got: [String] = []
        s.onSubmit = { got.append($0) }
        s.inputText = "   "
        #expect(!s.submit())
        s.inputText = "  open Safari \n"
        #expect(s.submit())
        #expect(got == ["open Safari"])
        #expect(s.inputText.isEmpty)
    }

    @Test func pauseAndResume() {
        let s = HUDState()
        var resumed = false
        s.onResume = { resumed = true }
        s.setPhase(.acting)
        s.pauseForHuman()
        #expect(s.phase == .pausedByHuman)
        #expect(s.pausedBanner == "Paused — you have control")
        s.resume()
        #expect(resumed)
        #expect(s.pausedBanner == nil)
        #expect(s.phase == .observing)
    }

    @Test func confirmationFlow() {
        let s = HUDState()
        var decisions: [Bool] = []
        s.onConfirm = { decisions.append($0) }
        s.requestConfirmation(HUDConfirmation(summary: "Delete", risk: .high, details: "d", countdown: 3))
        #expect(s.phase == .awaitingConfirmation)
        #expect(s.confirmation?.countdown == 3)
        s.confirm(true)
        #expect(s.confirmation == nil)
        #expect(s.phase == .acting)
        s.requestConfirmation(HUDConfirmation(summary: "Delete", risk: .medium, details: ""))
        s.confirm(false)
        #expect(s.phase == .idle)
        #expect(decisions == [true, false])
    }

    @Test func leavingPhaseClearsBannerAndConfirmation() {
        let s = HUDState()
        s.requestConfirmation(HUDConfirmation(summary: "x", risk: .medium, details: ""))
        s.setPhase(.thinking)
        #expect(s.confirmation == nil)
    }

    @Test func modeAndBackendCallbacks() {
        let s = HUDState()
        s.backendChoices = HUDBackendChoice.choices(from: .defaults)
        var modes: [AgentMode] = []
        var picked: [String] = []
        s.onModeChange = { modes.append($0) }
        s.onBackendSelect = { picked.append($0) }
        s.setMode(.act)
        s.setMode(.guide)
        s.selectBackend(id: "claude-cli")
        #expect(modes == [.guide])
        #expect(picked == ["claude-cli"])
        #expect(s.activeBackendName == "Claude")
    }

    @Test func resetToIdleClearsVolatileState() {
        let s = HUDState()
        s.micActive = true
        s.audioLevels = [0.5]
        s.partialTranscript = "hi"
        s.pauseForHuman()
        s.resetToIdle(status: "Stopped")
        #expect(s.phase == .idle)
        #expect(s.statusText == "Stopped")
        #expect(!s.micActive && s.audioLevels.isEmpty && s.partialTranscript.isEmpty)
        #expect(s.pausedBanner == nil)
    }

    @Test func usageFormatting() {
        let s = HUDState()
        s.updateUsage(costUSD: 0.0123, latencyMs: 842)
        #expect(s.costLatencyText == "$0.0123 · 842 ms")
    }

    @Test func backendTiers() {
        let tiers = Dictionary(uniqueKeysWithValues: HUDBackendChoice.choices(from: .defaults).map { ($0.id, $0.costTier) })
        #expect(tiers["ollama-local"] == .free)
        #expect(tiers["direct-api"] == .metered)
        #expect(tiers["claude-cli"] == .subscription)
    }

    @Test func resetToIdlePreservesCommsTranscript() {
        let s = HUDState()
        s.appendMessage(HUDMessage(role: .user, text: "Open Safari"))
        s.appendMessage(HUDMessage(role: .assistant, text: "Opened Safari.", steps: ["Focused Safari"]))
        s.resetToIdle(status: "Done")
        #expect(s.messages.count == 2)
        #expect(s.lastAssistantMessage?.text == "Opened Safari.")
    }

    @Test func friendlyBackendDisplayNamesAndUsageActivity() {
        let names = Dictionary(uniqueKeysWithValues: HUDBackendChoice.choices(from: .defaults).map { ($0.id, $0.name) })
        #expect(names["claude-cli"] == "Claude")
        #expect(names["agy-acp"] == "Antigravity")
        #expect(names["ollama-local"] == "Local AI")
        #expect(names["direct-api"] == "Direct API")

        let s = HUDState()
        #expect(!s.hasUsageActivity)
        s.updateUsage(latencyMs: 120)
        #expect(s.hasUsageActivity)
    }

    @Test func quickSuggestionsSubmitOrPrefillAndPermissionsCallbackFires() {
        let s = HUDState()
        var submitted: [String] = []
        var openedPermissions = 0
        s.onSubmit = { submitted.append($0) }
        s.onOpenPermissions = { openedPermissions += 1 }

        s.applySuggestion("Open Safari")
        #expect(submitted == ["Open Safari"])
        #expect(s.inputText.isEmpty)

        let beforeFocus = s.focusToken
        s.applySuggestion("Guide me through…")
        #expect(submitted == ["Open Safari"])
        #expect(s.inputText == "Guide me through ")
        #expect(s.focusToken == beforeFocus + 1)

        s.openPermissions()
        #expect(openedPermissions == 1)
    }

    @Test func typedSubmitWhileListeningClearsTranscriptAndOpensGraceWindow() {
        let s = HUDState()
        var submitted: [String] = []
        s.onSubmit = { submitted.append($0) }
        s.micActive = true
        s.setPhase(.listening)
        s.partialTranscript = "ambient background words"
        s.isTranscriptLingering = true
        s.inputText = "open Blender"

        let t0 = ContinuousClock.now
        #expect(!s.isInTypedSubmitGraceWindow(now: t0))
        #expect(s.submit(now: t0))
        #expect(submitted == ["open Blender"])
        #expect(s.inputText.isEmpty)
        #expect(s.partialTranscript.isEmpty)
        #expect(!s.isTranscriptLingering)
        #expect(s.isInTypedSubmitGraceWindow(now: t0))
        #expect(s.isInTypedSubmitGraceWindow(now: t0 + .milliseconds(1_499)))
        #expect(!s.isInTypedSubmitGraceWindow(now: t0 + .milliseconds(1_500)))
    }
}
