import XCTest
import FreefallCore
@testable import Control

final class FakeRegistrar: HotkeyRegistering, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private(set) var registered: [HotkeyConfig] = []
    private(set) var unregisterCount = 0
    var failNext: ControlError?

    func register(_ config: HotkeyConfig, handler: @escaping @Sendable () -> Void) throws {
        if let e = failNext { failNext = nil; throw e }
        lock.withLock { registered.append(config); self.handler = handler }
    }
    func unregister() { lock.withLock { unregisterCount += 1; handler = nil } }
    func press() { lock.withLock { handler }?() }
}

final class GlobalHotkeyManagerTests: XCTestCase {
    func testDefaultConfigIsCtrlSpace() {
        let m = GlobalHotkeyManager(registrar: FakeRegistrar())
        XCTAssertEqual(m.currentConfig, HotkeyConfig(keyCode: 49, modifiers: HotkeyConfig.controlMask))
    }

    func testRegisterAndPressYieldsEvents() async throws {
        let fake = FakeRegistrar()
        let m = GlobalHotkeyManager(registrar: fake)
        try m.register()
        XCTAssertTrue(m.isRegistered)
        XCTAssertEqual(fake.registered, [.defaultHotkey])
        fake.press(); fake.press()
        var it = m.presses.makeAsyncIterator()
        await it.next()
        await it.next()
        m.unregister()
        XCTAssertFalse(m.isRegistered)
        XCTAssertEqual(fake.unregisterCount, 1)
    }

    func testUnregisterWhenNotRegisteredIsNoOp() {
        let fake = FakeRegistrar()
        let m = GlobalHotkeyManager(registrar: fake)
        m.unregister()
        XCTAssertEqual(fake.unregisterCount, 0)
    }

    func testConfigChangeReRegistersWhenActive() throws {
        let fake = FakeRegistrar()
        let m = GlobalHotkeyManager(registrar: fake)
        try m.register()
        let new = HotkeyConfig(keyCode: 40, modifiers: HotkeyConfig.commandMask | HotkeyConfig.shiftMask)
        try m.update(config: new)
        XCTAssertEqual(fake.registered, [.defaultHotkey, new])
        XCTAssertEqual(m.currentConfig, new)
    }

    func testConfigChangeWhileUnregisteredDoesNotRegister() throws {
        let fake = FakeRegistrar()
        let m = GlobalHotkeyManager(registrar: fake)
        try m.update(config: HotkeyConfig(keyCode: 1, modifiers: 0))
        XCTAssertTrue(fake.registered.isEmpty)
        XCTAssertFalse(m.isRegistered)
    }

    func testSameConfigDoesNotReRegister() throws {
        let fake = FakeRegistrar()
        let m = GlobalHotkeyManager(registrar: fake)
        try m.register()
        try m.update(config: .defaultHotkey)
        XCTAssertEqual(fake.registered.count, 1)
    }

    func testRegistrationFailureLeavesUnregistered() {
        let fake = FakeRegistrar()
        fake.failNext = .hotkeyRegistrationFailed(status: -9878)
        let m = GlobalHotkeyManager(registrar: fake)
        XCTAssertThrowsError(try m.register())
        XCTAssertFalse(m.isRegistered)
    }

    func testCarbonModifierConversion() {
        XCTAssertEqual(CarbonModifiers.carbon(from: HotkeyConfig.controlMask), 4096)
        XCTAssertEqual(CarbonModifiers.carbon(from: HotkeyConfig.commandMask), 256)
        XCTAssertEqual(CarbonModifiers.carbon(from: HotkeyConfig.shiftMask), 512)
        XCTAssertEqual(CarbonModifiers.carbon(from: HotkeyConfig.optionMask), 2048)
        XCTAssertEqual(CarbonModifiers.carbon(from: HotkeyConfig.commandMask | HotkeyConfig.optionMask), 256 | 2048)
        XCTAssertEqual(CarbonModifiers.carbon(from: 0), 0)
    }
}
