import XCTest
import AppKit
import FreefallCore
@testable import Overlay

@MainActor
final class OverlayWindowControllerTests: XCTestCase {
    func testShowCreatesClickThroughPanelsPerScreen() throws {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            throw XCTSkip("AppKit panel creation is unavailable in a headless test environment")
        }

        let store = OverlayStore()
        store.add(OverlayDemo.items)
        let controller = OverlayWindowController(store: store)
        defer { controller.invalidate() }

        controller.show()

        XCTAssertEqual(controller.isShowing, true)
        XCTAssertEqual(controller.panelCount, screens.count)

        let infos = controller.panelInfo()
        XCTAssertEqual(infos.count, screens.count)
        for info in infos {
            XCTAssertTrue(info.ignoresMouseEvents, "panels must be click-through")
            XCTAssertEqual(info.level, NSWindow.Level.screenSaver.rawValue)
            XCTAssertFalse(info.canBecomeKey, "panels must never become key")
            XCTAssertFalse(info.canBecomeMain, "panels must never become main")
            XCTAssertTrue(info.isBorderless)
            XCTAssertTrue(info.isNonActivating, "panels must not activate the app")
            XCTAssertTrue(info.joinsAllSpaces)
            XCTAssertTrue(info.isFullScreenAuxiliary)
            XCTAssertTrue(info.isStationary)
            XCTAssertTrue(info.ignoresCycle)
            XCTAssertFalse(info.isOpaque, "panels must be transparent")
            XCTAssertFalse(info.hasShadow)
        }

        controller.hide()
        XCTAssertEqual(controller.isShowing, false)
        XCTAssertEqual(controller.panelCount, screens.count, "hide orders panels out but keeps them")
    }

    func testHideWithoutShowIsNoop() {
        let store = OverlayStore()
        let controller = OverlayWindowController(store: store)
        defer { controller.invalidate() }

        controller.hide()

        XCTAssertEqual(controller.isShowing, false)
        XCTAssertEqual(controller.panelCount, 0)
    }
}
