import AppKit
import Foundation
import Testing
@testable import HUD

@MainActor
struct HUDSnapshotTests {
    @Test func rendersAllStatesAsPNG() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hud-snap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try HUDSnapshotRenderer.renderAllStates(to: dir)
        #expect(urls.map(\.lastPathComponent) == [
            "idle.png", "listening.png", "acting.png", "paused.png",
            "confirmation.png", "onboarding.png", "settings.png", "comms.png", "bubble.png", "bubble_long.png",
        ])
        for url in urls {
            let data = try Data(contentsOf: url)
            #expect(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), "bad magic: \(url.lastPathComponent)")
            #expect(data.count > 2_000, "suspiciously small: \(url.lastPathComponent)")
        }
    }

    @Test func panelConfiguration() {
        let controller = HUDPanelController(state: HUDState())
        let info = controller.panelInfo()
        #expect(info.canBecomeKey && info.isNonActivating && info.isBorderless)
        #expect(info.joinsAllSpaces && info.isFullScreenAuxiliary)
        #expect(info.isMovableByWindowBackground)
        #expect(!controller.isVisible)
        #expect(!controller.hasCustomPosition)
    }

    @Test func panelTracksCustomPositionAndAnchorsTopEdgeOnExpand() {
        let state = HUDState()
        let controller = HUDPanelController(state: state)
        controller.reposition()
        #expect(!controller.hasCustomPosition)

        // Simulate user dragging the HUD to a custom position.
        let customOrigin = NSPoint(x: 180, y: 520)
        controller.panel.setFrameOrigin(customOrigin)
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: controller.panel))
        #expect(controller.hasCustomPosition)
        let anchoredTop = controller.panelFrame.maxY
        let anchoredLeft = controller.panelFrame.origin.x
        let compactHeight = controller.panelFrame.height

        // Expanding content (voice transcript) must grow downward keeping top-left anchored.
        state.partialTranscript = "open Safari and search for Hacker News top stories"
        controller.reposition()
        #expect(controller.hasCustomPosition)
        #expect(abs(controller.panelFrame.origin.x - anchoredLeft) <= 1)
        #expect(abs(controller.panelFrame.maxY - anchoredTop) <= 1)
        #expect(controller.panelFrame.height >= compactHeight)

        // Resetting position clears custom position and returns to top-center.
        controller.resetPosition()
        #expect(!controller.hasCustomPosition)
    }

    @Test func panelResignFocusDoesNotCrashAndClearsKey() {
        let controller = HUDPanelController(state: HUDState())
        controller.show()
        controller.resignFocus()
        #expect(!controller.panel.isKeyWindow)
        controller.hide()
    }

    @Test func pillUsesNativeVibrancy() {
        let controller = HUDPanelController(state: HUDState())
        let v = controller.vibrancyInfo()
        #expect(v.isHUDWindowMaterial && v.isBehindWindow && v.isAlwaysActive && v.isDarkAqua)
        #expect(v.hasMaskImage)
        #expect(v.cornerRadius == HUDPanelController.cornerRadius)
        #expect(v.cornerRadius == 20)
        #expect(v.borderWidth == 0)
        #expect(HUDPillView.width == 560)
    }

    @Test func vibrancyRoundedMaskImageIsNineSliceStretchable() {
        let mask = HUDVibrancy.roundedMaskImage(cornerRadius: 20)
        #expect(mask.size.width >= 40)
        #expect(mask.size.height >= 40)
        #expect(mask.capInsets.top == 20)
        #expect(mask.capInsets.left == 20)
        #expect(mask.capInsets.bottom == 20)
        #expect(mask.capInsets.right == 20)
        #expect(mask.resizingMode == .stretch)
    }
}
