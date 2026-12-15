import AppKit
import Foundation
import Testing
@testable import HUD

@MainActor
struct HUDCommsTests {
    @Test func appendMessageMarksUnreadOnlyWhenHiddenAndAssistant() {
        let s = HUDState()
        #expect(!s.isCommsVisible)
        #expect(!s.hasUnreadComms)

        s.appendMessage(HUDMessage(role: .user, text: "Draw a flowchart"))
        #expect(!s.hasUnreadComms)

        s.appendMessage(HUDMessage(role: .assistant, text: "Working on it…", isStreaming: true))
        #expect(s.hasUnreadComms)
        #expect(s.lastAssistantMessage?.isStreaming == true)

        var toggled = 0
        s.onToggleComms = { toggled += 1 }
        s.toggleComms()
        #expect(s.isCommsVisible)
        #expect(!s.hasUnreadComms)
        #expect(toggled == 1)

        s.appendMessage(HUDMessage(role: .assistant, text: "Finished.", steps: ["Focused Excalidraw"]))
        #expect(!s.hasUnreadComms)
    }

    @Test func syncMessagesUpdatesUnreadAndClearResets() {
        let s = HUDState()
        let first = HUDMessage(role: .assistant, text: "Step 1")
        s.syncMessages([first])
        #expect(s.hasUnreadComms)
        #expect(s.messages == [first])

        s.setCommsVisible(true)
        #expect(!s.hasUnreadComms)

        var cleared = 0
        s.onClearComms = { cleared += 1 }
        s.clearComms()
        #expect(s.messages.isEmpty)
        #expect(!s.hasUnreadComms)
        #expect(s.lastAssistantMessage == nil)
        #expect(cleared == 1)
    }

    @Test func commsPanelConfiguration() {
        let controller = HUDCommsPanelController(state: HUDState())
        let info = controller.panelInfo()
        #expect(info.canBecomeKey)
        #expect(info.isNonActivating)
        #expect(info.isBorderless)
        #expect(info.joinsAllSpaces)
        #expect(info.isFullScreenAuxiliary)
        #expect(info.isMovableByWindowBackground)
        #expect(!controller.isVisible)
    }

    @Test func commsPanelAnchorsBelowPillAndTogglesVisibility() {
        let state = HUDState()
        state.appendMessage(HUDMessage(role: .user, text: "Open Finder"))
        state.appendMessage(HUDMessage(role: .assistant, text: "Opened Finder window.", steps: ["Focused Finder"]))

        let controller = HUDCommsPanelController(state: state)
        let pillFrame = NSRect(x: 400, y: 760, width: HUDPillView.width, height: 100)

        controller.show(anchoredBelow: pillFrame)
        #expect(controller.isVisible)
        #expect(state.isCommsVisible)
        #expect(controller.panelFrame.width == HUDCommsView.width)
        #expect(controller.panelFrame.height >= HUDCommsView.minHeight)
        #expect(controller.panelFrame.height <= HUDCommsView.maxHeight)
        #expect(abs(controller.panelFrame.midX - pillFrame.midX) <= 1)
        #expect(abs(controller.panelFrame.maxY - (pillFrame.minY - HUDCommsPanelController.anchorGap)) <= 1)

        controller.toggle(anchoredBelow: pillFrame)
        #expect(!controller.isVisible)
        #expect(!state.isCommsVisible)

        controller.toggle(anchoredBelow: pillFrame)
        #expect(controller.isVisible)

        controller.hide()
        #expect(!controller.isVisible)
    }

    @Test func commsSnapshotRendersValidPNG() throws {
        let state = HUDSnapshotRenderer.sampleCommsState()
        let data = try HUDSnapshotRenderer.commsPNGData(for: state)
        #expect(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        #expect(data.count > 4_000)
    }

    @Test func commsUsesNativeVibrancy() {
        let controller = HUDCommsPanelController(state: HUDState())
        let v = controller.vibrancyInfo()
        #expect(v.isHUDWindowMaterial && v.isBehindWindow && v.isAlwaysActive && v.isDarkAqua)
        #expect(v.hasMaskImage)
        #expect(v.cornerRadius == 16)
        #expect(v.borderWidth == 0)
        #expect(HUDCommsView.width == 540)
    }
}
