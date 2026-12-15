import AppKit
import SwiftUI

/// Separate floating, user-draggable transcript panel anchored below the HUD pill.
@MainActor
public final class HUDCommsPanelController: NSObject, NSWindowDelegate {
    public static let anchorGap: CGFloat = 10
    public static let cornerRadius: CGFloat = 16

    public let state: HUDState
    private let panel: HUDPanel
    private let hosting: HUDHostingView<HUDCommsView>
    private let effectView: NSVisualEffectView
    private var lastAnchorFrame: NSRect?
    private var isSettingFrameProgrammatically = false
    public private(set) var hasCustomPosition = false

    public init(state: HUDState) {
        self.state = state
        let panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: HUDCommsView.width, height: HUDCommsView.minHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel = panel
        let hosting = HUDHostingView(rootView: HUDCommsView(state: state))
        self.hosting = hosting
        self.effectView = HUDVibrancy.makeEffectView(cornerRadius: Self.cornerRadius, hosting: hosting)
        super.init()

        hosting.rootView = HUDCommsView(state: state, onClose: { [weak self] in
            self?.hide()
        })
        panel.contentView = effectView
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.delegate = self
        panel.setAccessibilityIdentifier("comms.window")

        hosting.onIntrinsicSizeChange = { [weak self] in
            guard let self, self.isVisible else { return }
            self.updateFrame(anchoredBelow: self.lastAnchorFrame)
        }
    }

    public var isVisible: Bool { panel.isVisible }
    public var panelFrame: NSRect { panel.frame }

    public func show(anchoredBelow pillFrame: NSRect? = nil) {
        lastAnchorFrame = pillFrame ?? lastAnchorFrame
        updateFrame(anchoredBelow: lastAnchorFrame)
        panel.orderFrontRegardless()
        state.setCommsVisible(true)
    }

    public func hide() {
        panel.orderOut(nil)
        state.setCommsVisible(false)
    }

    public func toggle(anchoredBelow pillFrame: NSRect? = nil) {
        isVisible ? hide() : show(anchoredBelow: pillFrame)
    }

    public func resetPosition(anchoredBelow pillFrame: NSRect? = nil) {
        hasCustomPosition = false
        updateFrame(anchoredBelow: pillFrame ?? lastAnchorFrame)
    }

    /// Resizes smoothly to content height (clamped to minHeight...maxHeight) and anchors 10pt below the pill
    /// unless the user has manually dragged the panel to a custom position.
    public func updateFrame(anchoredBelow pillFrame: NSRect?) {
        if let pillFrame { lastAnchorFrame = pillFrame }
        effectView.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        let width = HUDCommsView.width
        let height = min(max(fitted.height, HUDCommsView.minHeight), HUDCommsView.maxHeight)
        let newSize = NSSize(width: width, height: height.rounded())

        let origin: NSPoint
        if hasCustomPosition {
            // Keep the top edge anchored where the user parked the panel.
            let currentTop = panel.frame.maxY
            origin = NSPoint(x: panel.frame.origin.x.rounded(), y: (currentTop - newSize.height).rounded())
        } else if let anchor = lastAnchorFrame, anchor.width > 0 {
            let x = (anchor.midX - newSize.width / 2).rounded()
            let y = (anchor.minY - Self.anchorGap - newSize.height).rounded()
            origin = NSPoint(x: x, y: y)
        } else {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
                ?? NSScreen.main ?? NSScreen.screens.first
            let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            origin = NSPoint(
                x: (area.midX - newSize.width / 2).rounded(),
                y: (area.maxY - 130 - newSize.height).rounded()
            )
        }

        let targetFrame = NSRect(origin: origin, size: newSize)
        guard targetFrame != panel.frame else { return }
        isSettingFrameProgrammatically = true
        panel.setFrame(targetFrame, display: true, animate: isVisible)
        effectView.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
        isSettingFrameProgrammatically = false
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isSettingFrameProgrammatically else { return }
        hasCustomPosition = true
    }

    /// Inspectable configuration for tests.
    public struct PanelInfo: Sendable, Equatable {
        public var level: Int
        public var canBecomeKey: Bool
        public var isNonActivating: Bool
        public var isBorderless: Bool
        public var joinsAllSpaces: Bool
        public var isFullScreenAuxiliary: Bool
        public var isMovableByWindowBackground: Bool
    }

    public func panelInfo() -> PanelInfo {
        PanelInfo(
            level: panel.level.rawValue,
            canBecomeKey: panel.canBecomeKey,
            isNonActivating: panel.styleMask.contains(.nonactivatingPanel),
            isBorderless: panel.styleMask.contains(.borderless),
            joinsAllSpaces: panel.collectionBehavior.contains(.canJoinAllSpaces),
            isFullScreenAuxiliary: panel.collectionBehavior.contains(.fullScreenAuxiliary),
            isMovableByWindowBackground: panel.isMovableByWindowBackground
        )
    }

    /// Inspectable vibrancy configuration for tests.
    public func vibrancyInfo() -> HUDPanelController.VibrancyInfo {
        HUDVibrancy.info(effectView)
    }
}
