import AppKit
import SwiftUI

/// Borderless, non-activating panel that never steals keyboard focus.
final class HUDBubblePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct HUDBubbleHostView: View {
    @Bindable var state: HUDState
    let onDismiss: () -> Void
    let onHoverChange: (Bool) -> Void

    var body: some View {
        Group {
            if let bubble = state.activeBubble {
                HUDBubbleView(
                    bubble: bubble,
                    useMaterial: true,
                    onDismiss: onDismiss,
                    onHoverChange: onHoverChange
                )
            } else {
                Color.clear
                    .frame(width: HUDBubbleView.minWidth, height: HUDBubbleView.minHeight)
            }
        }
    }
}

/// Manages a Skydive-style floating speech bubble anchored 8pt centered below the HUD pill.
@MainActor
public final class HUDBubblePanelController {
    public static let anchorGap: CGFloat = 8
    public static let cornerRadius: CGFloat = HUDBubbleView.cornerRadius

    public let state: HUDState
    private let panel: HUDBubblePanel
    private let hosting: HUDHostingView<HUDBubbleHostView>
    private let effectView: NSVisualEffectView
    private var lastAnchorFrame: NSRect?
    private var dismissTask: Task<Void, Never>?
    private var activeBubbleID: UUID?
    private var remainingDismissMs: Int = 0
    private var dismissTimerStartedAt: ContinuousClock.Instant?
    public private(set) var isHovering: Bool = false

    public init(state: HUDState) {
        self.state = state
        let panel = HUDBubblePanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: HUDBubbleView.minWidth,
                height: HUDBubbleView.minHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel = panel

        let placeholder = HUDHostingView(
            rootView: HUDBubbleHostView(state: state, onDismiss: {}, onHoverChange: { _ in })
        )
        self.hosting = placeholder
        self.effectView = HUDVibrancy.makeEffectView(cornerRadius: Self.cornerRadius, hosting: placeholder)

        placeholder.rootView = HUDBubbleHostView(
            state: state,
            onDismiss: { [weak self] in
                self?.dismiss()
            },
            onHoverChange: { [weak self] hovering in
                self?.setHovering(hovering)
            }
        )

        panel.contentView = effectView
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.ignoresMouseEvents = false
        panel.setAccessibilityIdentifier("hud.bubble.window")

        placeholder.onIntrinsicSizeChange = { [weak self] in
            guard let self, self.isVisible else { return }
            self.updateFrame(anchoredBelow: self.lastAnchorFrame)
        }
    }

    public var isVisible: Bool { panel.isVisible }
    public var panelFrame: NSRect { panel.frame }

    /// Click-through toggle; defaults to `false` so clicking the bubble dismisses it.
    public var ignoresMouseEvents: Bool {
        get { panel.ignoresMouseEvents }
        set { panel.ignoresMouseEvents = newValue }
    }

    /// Displays `bubble` anchored 8pt centered below `pillFrame`, resetting any pending auto-dismiss timer.
    public func show(_ bubble: HUDBubble, anchoredBelow pillFrame: NSRect? = nil) {
        dismissTask?.cancel()
        dismissTask = nil
        dismissTimerStartedAt = nil
        isHovering = false

        state.showBubble(bubble)
        guard let active = state.activeBubble else {
            activeBubbleID = nil
            remainingDismissMs = 0
            panel.orderOut(nil)
            return
        }

        activeBubbleID = active.id
        remainingDismissMs = active.durationMs
        lastAnchorFrame = pillFrame ?? lastAnchorFrame
        updateFrame(anchoredBelow: lastAnchorFrame)
        panel.orderFrontRegardless()

        if active.durationMs > 0 {
            scheduleDismiss(bubbleID: active.id, delayMs: active.durationMs)
        }
    }

    /// Pauses the auto-dismiss countdown while the user hovers to read, and resumes on hover exit.
    public func setHovering(_ hovering: Bool) {
        guard hovering != isHovering else { return }
        isHovering = hovering

        guard let id = activeBubbleID, state.activeBubble?.id == id else { return }

        if hovering {
            if let started = dismissTimerStartedAt {
                let elapsed = started.duration(to: .now)
                let elapsedMs = Int(elapsed.components.seconds * 1_000)
                    + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
                remainingDismissMs = max(remainingDismissMs - max(elapsedMs, 0), 1)
            }
            dismissTask?.cancel()
            dismissTask = nil
            dismissTimerStartedAt = nil
        } else if remainingDismissMs > 0 {
            scheduleDismiss(bubbleID: id, delayMs: remainingDismissMs)
        }
    }

    /// Dismisses the bubble immediately and cancels any pending auto-dismiss timer.
    public func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        dismissTimerStartedAt = nil
        activeBubbleID = nil
        remainingDismissMs = 0
        isHovering = false
        panel.orderOut(nil)
        state.dismissBubble()
    }

    /// Alias for `dismiss()`.
    public func hide() {
        dismiss()
    }

    /// Measures text via `HUDBubbleLayout.measure` and cross-checks actual SwiftUI `fittingSize`
    /// so wrapped text never truncates, then anchors 8pt centered below `pillFrame`.
    public func updateFrame(anchoredBelow pillFrame: NSRect?) {
        if let pillFrame { lastAnchorFrame = pillFrame }

        let text = state.activeBubble?.text ?? ""
        let measured = HUDBubbleLayout.measure(text: text)

        // Pre-constrain width so SwiftUI's fittingSize reflects the real wrapped height at target width.
        if abs(panel.frame.width - measured.size.width) > 0.5 {
            panel.setFrame(
                NSRect(origin: panel.frame.origin, size: NSSize(width: measured.size.width, height: measured.size.height)),
                display: false
            )
        }
        effectView.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let fittedHeight = ceil(hosting.fittingSize.height) + 4
        let resolvedHeight: CGFloat
        if measured.requiresScroll {
            resolvedHeight = measured.size.height
        } else {
            resolvedHeight = min(max(measured.size.height, fittedHeight), HUDBubbleLayout.maxHeight).rounded(.up)
        }
        let newSize = NSSize(width: measured.size.width, height: resolvedHeight)

        let origin: NSPoint
        if let anchor = lastAnchorFrame, anchor.width > 0 {
            origin = NSPoint(
                x: (anchor.midX - newSize.width / 2).rounded(),
                y: (anchor.minY - Self.anchorGap - newSize.height).rounded()
            )
        } else {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
                ?? NSScreen.main ?? NSScreen.screens.first
            let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            origin = NSPoint(
                x: (area.midX - newSize.width / 2).rounded(),
                y: (area.maxY - 120 - newSize.height).rounded()
            )
        }

        let targetFrame = NSRect(origin: origin, size: newSize)
        panel.setFrame(targetFrame, display: true)
        effectView.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
    }

    private func scheduleDismiss(bubbleID: UUID, delayMs: Int) {
        dismissTask?.cancel()
        dismissTimerStartedAt = .now
        dismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(delayMs))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  !self.isHovering,
                  self.state.activeBubble?.id == bubbleID
            else { return }
            self.dismiss()
        }
    }

    /// Inspectable configuration for tests.
    public struct PanelInfo: Sendable, Equatable {
        public var level: Int
        public var canBecomeKey: Bool
        public var isNonActivating: Bool
        public var isBorderless: Bool
        public var joinsAllSpaces: Bool
        public var isFullScreenAuxiliary: Bool
        public var ignoresMouseEvents: Bool
    }

    public func panelInfo() -> PanelInfo {
        PanelInfo(
            level: panel.level.rawValue,
            canBecomeKey: panel.canBecomeKey,
            isNonActivating: panel.styleMask.contains(.nonactivatingPanel),
            isBorderless: panel.styleMask.contains(.borderless),
            joinsAllSpaces: panel.collectionBehavior.contains(.canJoinAllSpaces),
            isFullScreenAuxiliary: panel.collectionBehavior.contains(.fullScreenAuxiliary),
            ignoresMouseEvents: panel.ignoresMouseEvents
        )
    }

    /// Inspectable vibrancy configuration for tests.
    public func vibrancyInfo() -> HUDPanelController.VibrancyInfo {
        HUDVibrancy.info(effectView)
    }
}
