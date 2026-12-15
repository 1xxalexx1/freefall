import Testing
import FreefallCore
@testable import HUD

/// M2/M3/M4 HUD state additions: speed profile, mic toggle, settings hook, hybrid split.
@MainActor
struct HUDStateInteractionTests {
    @Test func speedProfileChangeFiresCallback() {
        let s = HUDState()
        var picked: [SpeedProfile] = []
        s.onSpeedProfileChange = { picked.append($0) }
        s.setSpeedProfile(.careful)
        s.setSpeedProfile(.careful)
        s.setSpeedProfile(.fastest)
        #expect(picked == [.careful, .fastest])
        #expect(s.speedProfile == .fastest)
    }

    @Test func syncSpeedProfileDoesNotFire() {
        let s = HUDState()
        var fired = 0
        s.onSpeedProfileChange = { _ in fired += 1 }
        s.syncSpeedProfile(.fastest)
        #expect(fired == 0)
        #expect(s.speedProfile == .fastest)
    }

    @Test func micToggleFiresCallbackWhenActive() {
        let s = HUDState()
        var toggles = 0
        s.onToggleMic = { toggles += 1 }
        s.micActive = true
        s.toggleMic()
        #expect(toggles == 1)
        #expect(s.micActive)
    }

    @Test func openSettingsFiresCallback() {
        let s = HUDState()
        var opens = 0
        s.onOpenSettings = { opens += 1 }
        s.openSettings()
        #expect(opens == 1)
    }

    @Test func hybridSplitSelection() {
        let s = HUDState()
        s.backendChoices = HUDBackendChoice.choices(from: .defaults)
        s.hybridSplitAvailable = true
        var picked: [String] = []
        s.onBackendSelect = { picked.append($0) }

        s.selectBackend(id: HUDState.hybridSplitID)
        #expect(s.hybridSplitActive)
        #expect(s.activeBackendID == nil)
        #expect(s.activeBackendName == HUDState.hybridSplitName)

        s.selectBackend(id: "claude-cli")
        #expect(!s.hybridSplitActive)
        #expect(s.activeBackendID == "claude-cli")
        #expect(picked == [HUDState.hybridSplitID, "claude-cli"])
    }

    @Test func syncHybridSplitDoesNotFireBackendCallback() {
        let s = HUDState()
        var picked: [String] = []
        s.onBackendSelect = { picked.append($0) }
        s.setHybridSplitAvailable(true)
        s.syncHybridSplit(active: true)
        #expect(s.hybridSplitAvailable && s.hybridSplitActive)
        #expect(picked.isEmpty)
    }

    @Test func backendChoicesCarryHonestLatencyNotes() {
        let choices = HUDBackendChoice.choices(from: .defaults)
        let byID = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0) })
        #expect(byID["direct-api"]?.latencyNote == nil)
        #expect(byID["ollama-local"]?.latencyNote == nil)
        #expect(byID["agy-acp"]?.latencyNote == HUDBackendChoice.harnessLatencyNote)
        #expect(byID["claude-cli"]?.latencyNote == HUDBackendChoice.harnessLatencyNote)
        #expect(byID["agy-acp"]?.costTier.badge == "Sub $0")
        #expect(byID["ollama-local"]?.costTier.badge == "Local $0")
        #expect(byID["direct-api"]?.costTier.badge == "API")
    }

    @Test func resetToIdleKeepsBackendAndSpeed() {
        let s = HUDState()
        s.backendChoices = HUDBackendChoice.choices(from: .defaults)
        s.selectBackend(id: "claude-cli")
        s.setSpeedProfile(.careful)
        s.resetToIdle()
        #expect(s.activeBackendID == "claude-cli")
        #expect(s.speedProfile == .careful)
        #expect(!s.micActive)
    }
}
