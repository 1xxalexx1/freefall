import AppKit
import Foundation
import SwiftUI
import Testing
@testable import HUD

@MainActor
struct HUDBubbleTests {
    @Test func bubbleStateShowAndDismiss() {
        let state = HUDState()
        var dismissed = 0
        state.onDismissBubble = { dismissed += 1 }

        // Empty or whitespace-only bubble is ignored.
        state.showBubble(HUDBubble(text: "   \n ", durationMs: 2_000))
        #expect(state.activeBubble == nil)

        // Dismissing when empty is a no-op.
        state.dismissBubble()
        #expect(dismissed == 0)

        let bubble = HUDBubble(text: "Clicked Search in Safari.", durationMs: 3_000)
        state.showBubble(bubble)
        #expect(state.activeBubble == bubble)

        state.dismissBubble()
        #expect(state.activeBubble == nil)
        #expect(dismissed == 1)
    }

    @Test func bubblePanelConfigurationAndVibrancy() {
        let controller = HUDBubblePanelController(state: HUDState())
        let info = controller.panelInfo()
        #expect(!info.canBecomeKey)
        #expect(info.isNonActivating)
        #expect(info.isBorderless)
        #expect(info.joinsAllSpaces)
        #expect(info.isFullScreenAuxiliary)
        #expect(!info.ignoresMouseEvents)
        #expect(!controller.isVisible)

        controller.ignoresMouseEvents = true
        #expect(controller.panelInfo().ignoresMouseEvents)

        let v = controller.vibrancyInfo()
        #expect(v.isHUDWindowMaterial && v.isBehindWindow && v.isAlwaysActive && v.isDarkAqua)
        #expect(v.hasMaskImage)
        #expect(v.cornerRadius == 14)
        #expect(v.borderWidth == 0)
    }

    @Test func bubblePanelAnchors8ptCenteredBelowPill() {
        let state = HUDState()
        let controller = HUDBubblePanelController(state: state)
        let pillFrame = NSRect(x: 400, y: 760, width: HUDPillView.width, height: 83)

        controller.show(
            HUDBubble(text: "Opened Safari and loaded Hacker News.", durationMs: 0),
            anchoredBelow: pillFrame
        )
        #expect(controller.isVisible)
        #expect(state.activeBubble != nil)
        #expect(controller.panelFrame.width >= HUDBubbleView.minWidth)
        #expect(controller.panelFrame.width <= HUDBubbleView.maxWidth)
        #expect(abs(controller.panelFrame.midX - pillFrame.midX) <= 1)
        #expect(abs(controller.panelFrame.maxY - (pillFrame.minY - HUDBubblePanelController.anchorGap)) <= 1)

        controller.dismiss()
        #expect(!controller.isVisible)
        #expect(state.activeBubble == nil)
    }

    @Test func bubbleAutoDismissesAndResetsOnNewBubble() async throws {
        let state = HUDState()
        let controller = HUDBubblePanelController(state: state)
        let pillFrame = NSRect(x: 400, y: 760, width: HUDPillView.width, height: 83)

        // First bubble with short timeout, immediately replaced by a longer one.
        let first = HUDBubble(text: "First message", durationMs: 40)
        let second = HUDBubble(text: "Second message replaces first", durationMs: 120)
        controller.show(first, anchoredBelow: pillFrame)
        controller.show(second, anchoredBelow: pillFrame)

        // After 65ms, first's timer would have fired, but second must still be active.
        try await Task.sleep(for: .milliseconds(65))
        #expect(controller.isVisible)
        #expect(state.activeBubble?.id == second.id)

        // After second's timer elapses, bubble is auto-dismissed.
        try await Task.sleep(for: .milliseconds(120))
        #expect(!controller.isVisible)
        #expect(state.activeBubble == nil)
    }

    @Test func bubbleLayoutShortTextStaysCompactAndLongTextExpandsSmoothly() {
        let short = HUDBubbleLayout.measure(text: "Done.")
        #expect(short.size.width >= HUDBubbleLayout.minWidth)
        #expect(short.size.width <= HUDBubbleLayout.maxWidth)
        #expect(short.size.height >= HUDBubbleLayout.minHeight)
        #expect(!short.requiresScroll)

        let longText = "I checked your calendar for tomorrow and found two overlapping meetings at 2:00 PM. I drafted a polite reschedule note to Jordan suggesting 3:30 PM instead, and highlighted the Send button on screen so you can review it before sending."
        let long = HUDBubbleLayout.measure(text: longText)
        #expect(long.size.width == HUDBubbleLayout.maxWidth)
        #expect(long.size.height > 90)
        #expect(long.size.height <= HUDBubbleLayout.maxHeight)
        #expect(!long.requiresScroll)

        let veryLong = Array(repeating: longText, count: 6).joined(separator: " ")
        let scrolled = HUDBubbleLayout.measure(text: veryLong)
        #expect(scrolled.size.width == HUDBubbleLayout.maxWidth)
        #expect(scrolled.size.height == HUDBubbleLayout.maxHeight)
        #expect(scrolled.requiresScroll)
    }

    @Test func bubbleHoverPausesAndResumesAutoDismiss() async throws {
        let state = HUDState()
        let controller = HUDBubblePanelController(state: state)
        let pillFrame = NSRect(x: 400, y: 760, width: HUDPillView.width, height: 83)

        let bubble = HUDBubble(text: "Hover keeps this bubble open.", durationMs: 80)
        controller.show(bubble, anchoredBelow: pillFrame)
        controller.setHovering(true)

        // Longer than the full 80ms timeout: must remain visible while hovered.
        try await Task.sleep(for: .milliseconds(130))
        #expect(controller.isVisible)
        #expect(state.activeBubble?.id == bubble.id)

        // Exiting hover resumes remaining countdown and dismisses cleanly.
        controller.setHovering(false)
        try await Task.sleep(for: .milliseconds(140))
        #expect(!controller.isVisible)
        #expect(state.activeBubble == nil)
    }

    @Test func audioLevelUpdatesAreThrottledTo55ms() {
        let state = HUDState()
        let t0 = ContinuousClock.now

        #expect(state.updateAudioLevel(0.2, now: t0))
        #expect(state.audioLevels == [0.2])

        // Within 55ms -> dropped.
        #expect(!state.updateAudioLevel(0.4, now: t0 + .milliseconds(16)))
        #expect(!state.updateAudioLevel(0.6, now: t0 + .milliseconds(54)))
        #expect(state.audioLevels == [0.2])

        // At >= 55ms -> published.
        #expect(state.updateAudioLevel(0.8, now: t0 + .milliseconds(55)))
        #expect(state.audioLevels == [0.2, 0.8])

        // Caps at 24 samples.
        for i in 1...30 {
            let t = t0 + .milliseconds(55 * (i + 1))
            #expect(state.updateAudioLevel(Float(i) / 30.0, now: t))
        }
        #expect(state.audioLevels.count == HUDState.maxAudioLevelSamples)

        // resetToIdle clears throttle timestamp so next sample publishes immediately.
        state.resetToIdle()
        #expect(state.audioLevels.isEmpty)
        #expect(state.updateAudioLevel(0.5, now: t0))
        #expect(state.audioLevels == [0.5])
    }

    @Test func blenderLauncherBubbleFitsWithZeroTruncation() {
        let text = "I opened Blender 5.3.1 myself and it's running. Focusing the app showed no window, so I launched it through Spotlight and the Blender Launcher."
        let measured = HUDBubbleLayout.measure(text: text)
        #expect(measured.size.width == HUDBubbleLayout.maxWidth)
        #expect(!measured.requiresScroll)
        #expect(measured.size.height <= HUDBubbleLayout.maxHeight)

        let bubble = HUDBubble(text: text, durationMs: 0, style: .success)
        let hosting = NSHostingView(rootView: HUDBubbleView(bubble: bubble, useMaterial: false))
        hosting.frame = NSRect(x: 0, y: 0, width: measured.size.width, height: 10)
        hosting.layoutSubtreeIfNeeded()
        let actualFittedHeight = ceil(hosting.fittingSize.height)
        #expect(measured.size.height >= actualFittedHeight)

        let state = HUDState()
        let controller = HUDBubblePanelController(state: state)
        let pillFrame = NSRect(x: 400, y: 760, width: HUDPillView.width, height: 83)
        controller.show(bubble, anchoredBelow: pillFrame)
        #expect(controller.panelFrame.width == measured.size.width)
        #expect(controller.panelFrame.height >= actualFittedHeight)
        controller.dismiss()
    }

    @Test func pillGuardsTextFieldSubmitWhileActing() {
        #expect(!HUDPillView.shouldAllowTextFieldSubmit(phase: .acting))
        for phase in HUDPhase.allCases where phase != .acting {
            #expect(HUDPillView.shouldAllowTextFieldSubmit(phase: phase))
        }
    }
}
