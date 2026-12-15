import AppKit
import SwiftUI

/// Borderless non-activating panel that can still take key status for text input.
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Hosting view that reports intrinsic-size changes so the panel can follow its content.
final class HUDHostingView<Content: View>: NSHostingView<Content> {
    var onIntrinsicSizeChange: (@MainActor () -> Void)?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        sizingOptions = [.intrinsicContentSize]
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        let callback = onIntrinsicSizeChange
        DispatchQueue.main.async { MainActor.assumeIsolated { callback?() } }
    }
}

/// Real macOS vibrancy container: dark `.hudWindow` behind-window blur masked with a 9-slice
/// anti-aliased rounded `NSImage` (`maskImage`). Never applies `CALayer.borderWidth` or
/// `CALayer.cornerRadius` directly to `NSVisualEffectView` so backdrop corners stay razor-sharp.
enum HUDVibrancy {
    @MainActor
    static func roundedMaskImage(cornerRadius: CGFloat) -> NSImage {
        let radius = max(1, cornerRadius)
        let edge = radius * 2 + 2
        let size = NSSize(width: edge, height: edge)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    @MainActor
    static func makeEffectView(cornerRadius: CGFloat, hosting: NSView) -> NSVisualEffectView {
        let effect = NSVisualEffectView(frame: hosting.frame)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .darkAqua)
        effect.maskImage = roundedMaskImage(cornerRadius: cornerRadius)
        effect.autoresizingMask = [.width, .height]
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        return effect
    }

    @MainActor
    static func info(_ effect: NSVisualEffectView) -> HUDPanelController.VibrancyInfo {
        HUDPanelController.VibrancyInfo(
            isHUDWindowMaterial: effect.material == .hudWindow,
            isBehindWindow: effect.blendingMode == .behindWindow,
            isAlwaysActive: effect.state == .active,
            isDarkAqua: effect.appearance?.name == .darkAqua,
            hasMaskImage: effect.maskImage != nil,
            cornerRadius: effect.maskImage?.capInsets.top ?? 0,
            masksToBounds: effect.layer?.masksToBounds ?? false,
            borderWidth: effect.layer?.borderWidth ?? 0)
    }
}

@MainActor
public final class HUDPanelController: NSObject, NSWindowDelegate {
    public static let cornerRadius: CGFloat = 20

    public let state: HUDState
    public var onFrameChange: (@MainActor (NSRect) -> Void)?
    let panel: HUDPanel
    private let hosting: HUDHostingView<HUDPillView>
    private let effectView: NSVisualEffectView
    private var isSettingFrameProgrammatically = false
    public private(set) var hasCustomPosition = false

    public init(state: HUDState) {
        self.state = state
        let hosting = HUDHostingView(rootView: HUDPillView(state: state))
        self.hosting = hosting
        let panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: HUDPillView.width, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        let effectView = HUDVibrancy.makeEffectView(cornerRadius: Self.cornerRadius, hosting: hosting)
        self.effectView = effectView
        self.panel = panel
        super.init()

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
        panel.setAccessibilityIdentifier("hud.panel")
        hosting.onIntrinsicSizeChange = { [weak self] in self?.reposition() }
    }

    public var isVisible: Bool { panel.isVisible }
    public var panelFrame: NSRect { panel.frame }

    public func show() {
        reposition()
        panel.orderFrontRegardless()
        panel.makeKey()
        state.requestFocus()
    }

    public func hide() { panel.orderOut(nil) }

    public func toggle() { isVisible ? hide() : show() }

    /// Clears any user-dragged custom position and re-anchors top-center.
    public func resetPosition() {
        hasCustomPosition = false
        reposition()
    }

    /// Immediately returns keyboard focus to the user's previously active application.
    public func resignFocus() {
        panel.resignKey()
        NSApp?.deactivate()
    }

    /// Sizes the panel to its content and pins it top-center on the screen under the mouse,
    /// or preserves the top-left anchor (`origin.x`, `maxY`) when the user has dragged the HUD.
    public func reposition() {
        effectView.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        let size = NSSize(
            width: max(fitted.width, HUDPillView.width).rounded(),
            height: fitted.height.rounded()
        )
        guard size.width > 0, size.height > 0 else { return }

        let origin: NSPoint
        if hasCustomPosition {
            let currentTop = panel.frame.maxY
            origin = NSPoint(
                x: panel.frame.origin.x.rounded(),
                y: (currentTop - size.height).rounded()
            )
        } else {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
                ?? NSScreen.main ?? NSScreen.screens.first
            let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            origin = NSPoint(
                x: (area.midX - size.width / 2).rounded(),
                y: (area.maxY - size.height - 12).rounded()
            )
        }

        let frame = NSRect(origin: origin, size: size)
        isSettingFrameProgrammatically = true
        panel.setFrame(frame, display: true)
        effectView.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
        isSettingFrameProgrammatically = false
        onFrameChange?(frame)
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isSettingFrameProgrammatically else { return }
        hasCustomPosition = true
        onFrameChange?(panel.frame)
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
        PanelInfo(level: panel.level.rawValue, canBecomeKey: panel.canBecomeKey,
                  isNonActivating: panel.styleMask.contains(.nonactivatingPanel),
                  isBorderless: panel.styleMask.contains(.borderless),
                  joinsAllSpaces: panel.collectionBehavior.contains(.canJoinAllSpaces),
                  isFullScreenAuxiliary: panel.collectionBehavior.contains(.fullScreenAuxiliary),
                  isMovableByWindowBackground: panel.isMovableByWindowBackground)
    }

    /// Inspectable vibrancy configuration for tests.
    public struct VibrancyInfo: Sendable, Equatable {
        public var isHUDWindowMaterial: Bool
        public var isBehindWindow: Bool
        public var isAlwaysActive: Bool
        public var isDarkAqua: Bool
        public var hasMaskImage: Bool
        public var cornerRadius: CGFloat
        public var masksToBounds: Bool
        public var borderWidth: CGFloat
    }

    public func vibrancyInfo() -> VibrancyInfo {
        HUDVibrancy.info(effectView)
    }
}
