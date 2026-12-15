import AppKit
import SwiftUI
import FreefallCore

/// Inspectable panel configuration for tests and callers.
public struct OverlayPanelInfo: Sendable, Equatable {
    public var ignoresMouseEvents: Bool
    public var level: Int
    public var canBecomeKey: Bool
    public var canBecomeMain: Bool
    public var isOpaque: Bool
    public var hasShadow: Bool
    public var isBorderless: Bool
    public var isNonActivating: Bool
    public var joinsAllSpaces: Bool
    public var isFullScreenAuxiliary: Bool
    public var isStationary: Bool
    public var ignoresCycle: Bool

    public init(
        ignoresMouseEvents: Bool,
        level: Int,
        canBecomeKey: Bool,
        canBecomeMain: Bool,
        isOpaque: Bool,
        hasShadow: Bool,
        isBorderless: Bool,
        isNonActivating: Bool,
        joinsAllSpaces: Bool,
        isFullScreenAuxiliary: Bool,
        isStationary: Bool,
        ignoresCycle: Bool
    ) {
        self.ignoresMouseEvents = ignoresMouseEvents
        self.level = level
        self.canBecomeKey = canBecomeKey
        self.canBecomeMain = canBecomeMain
        self.isOpaque = isOpaque
        self.hasShadow = hasShadow
        self.isBorderless = isBorderless
        self.isNonActivating = isNonActivating
        self.joinsAllSpaces = joinsAllSpaces
        self.isFullScreenAuxiliary = isFullScreenAuxiliary
        self.isStationary = isStationary
        self.ignoresCycle = ignoresCycle
    }
}

/// Click-through transparent annotation panel that can never take key/main
/// status, so drawing annotations never steals focus from the active app.
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Bridge between the observable store and the pure item view.
private struct StoreOverlayView: View {
    let store: OverlayStore
    let screenFrame: Rect

    var body: some View {
        OverlayView(items: store.items, screenFrame: screenFrame)
    }
}

/// Owns one full-screen click-through `NSPanel` per `NSScreen`, rendering the
/// store's items in each panel. Panels are rebuilt when the screen layout
/// changes (`NSApplication.didChangeScreenParameters`) and are shown with
/// `orderFrontRegardless`, so they never activate the app.
@MainActor
public final class OverlayWindowController {
    public let store: OverlayStore
    public private(set) var isShowing = false

    private var panels: [OverlayPanel] = []
    private var screensSignature: [String] = []
    /// Notification observer token; only touched on the main thread (init,
    /// deinit). `nonisolated(unsafe)` so a non-Sendable Foundation token can be
    /// released in a nonisolated deinit without a data race.
    private nonisolated(unsafe) var observerToken: NSObjectProtocol!

    public init(store: OverlayStore) {
        self.store = store
        observerToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screensChanged()
            }
        }
    }

    deinit {
        if let observerToken {
            NotificationCenter.default.removeObserver(observerToken)
        }
    }

    public func show() {
        if panels.isEmpty || screensSignature != currentScreensSignature() {
            rebuildPanels()
        }
        isShowing = true
        panels.forEach { $0.orderFrontRegardless() }
    }

    public func hide() {
        isShowing = false
        panels.forEach { $0.orderOut(nil) }
    }

    /// Tears down all panels and stops observing screen-layout changes.
    public func invalidate() {
        hide()
        panels.forEach { $0.close() }
        panels.removeAll()
        screensSignature = []
    }

    public var panelCount: Int { panels.count }

    public func panelInfo() -> [OverlayPanelInfo] {
        panels.map { panel in
            OverlayPanelInfo(
                ignoresMouseEvents: panel.ignoresMouseEvents,
                level: panel.level.rawValue,
                canBecomeKey: panel.canBecomeKey,
                canBecomeMain: panel.canBecomeMain,
                isOpaque: panel.isOpaque,
                hasShadow: panel.hasShadow,
                isBorderless: panel.styleMask.contains(.borderless),
                isNonActivating: panel.styleMask.contains(.nonactivatingPanel),
                joinsAllSpaces: panel.collectionBehavior.contains(.canJoinAllSpaces),
                isFullScreenAuxiliary: panel.collectionBehavior.contains(.fullScreenAuxiliary),
                isStationary: panel.collectionBehavior.contains(.stationary),
                ignoresCycle: panel.collectionBehavior.contains(.ignoresCycle)
            )
        }
    }

    private func screensChanged() {
        guard !panels.isEmpty else { return }
        rebuildPanels()
        if isShowing {
            panels.forEach { $0.orderFrontRegardless() }
        }
    }

    private func currentScreensSignature() -> [String] {
        NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? Int) ?? 0
            let f = screen.frame
            return "\(id)|\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width)),\(Int(f.height))"
        }
    }

    private func rebuildPanels() {
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()

        let screens = NSScreen.screens
        screensSignature = screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? Int) ?? 0
            let f = screen.frame
            return "\(id)|\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width)),\(Int(f.height))"
        }
        guard !screens.isEmpty else { return }

        let primaryHeight: Double
        if let primary = screens.first(where: { $0.frame.origin.x == 0 && $0.frame.origin.y == 0 }) {
            primaryHeight = primary.frame.height
        } else {
            primaryHeight = screens[0].frame.height
        }
        let converter = CoordinateConverter(primaryScreenHeight: primaryHeight)

        for screen in screens {
            let frame = screen.frame
            let cgRect = converter.appKitToCG(Rect(
                x: frame.origin.x,
                y: frame.origin.y,
                width: frame.width,
                height: frame.height
            ))
            panels.append(makePanel(appKitFrame: frame, cgFrame: cgRect))
        }
    }

    private func makePanel(appKitFrame: NSRect, cgFrame: Rect) -> OverlayPanel {
        let panel = OverlayPanel(
            contentRect: appKitFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(
            rootView: StoreOverlayView(store: store, screenFrame: cgFrame)
        )
        panel.setFrame(appKitFrame, display: false)
        panel.contentView = hosting
        hosting.autoresizingMask = [.width, .height]
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        return panel
    }
}
