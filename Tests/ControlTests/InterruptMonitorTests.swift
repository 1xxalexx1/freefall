import XCTest
import FreefallCore
@testable import Control

final class FakeTapProvider: EventTapProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (RawInputEvent) -> Void)?
    var failWith: ControlError?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start(handler: @escaping @Sendable (RawInputEvent) -> Void) throws {
        if let failWith { throw failWith }
        lock.withLock { self.handler = handler; startCount += 1 }
    }
    func stop() { lock.withLock { handler = nil; stopCount += 1 } }
    func emit(_ e: RawInputEvent) { lock.withLock { handler }?(e) }
    var hasHandler: Bool { lock.withLock { handler != nil } }
}

final class InterruptMonitorTests: XCTestCase {
    func testStartFailureThrowsClearError() {
        let fake = FakeTapProvider()
        fake.failWith = .eventTapUnavailable
        let monitor = InterruptMonitor(provider: fake)
        XCTAssertThrowsError(try monitor.start()) { error in
            XCTAssertEqual(error as? ControlError, .eventTapUnavailable)
            XCTAssertTrue((error as? LocalizedError)?.errorDescription?.contains("Accessibility") == true)
        }
        XCTAssertFalse(monitor.isRunning)
    }

    func testEventsFlowThroughStateMachine() async throws {
        let fake = FakeTapProvider()
        let monitor = InterruptMonitor(provider: fake)
        try monitor.start()
        XCTAssertTrue(monitor.isRunning)

        fake.emit(RawInputEvent(kind: .mouseMoved, location: Point(x: 10, y: 10)))   // anchor
        fake.emit(RawInputEvent(kind: .mouseMoved, location: Point(x: 12, y: 10)))   // deadzone
        fake.emit(RawInputEvent(kind: .mouseMoved, location: Point(x: 50, y: 10),
                                userData: SyntheticEventTag.value))                  // synthetic
        fake.emit(RawInputEvent(kind: .leftMouseDown))
        fake.emit(RawInputEvent(kind: .keyDown, keyCode: 53, timestamp: 1))
        fake.emit(RawInputEvent(kind: .keyDown, keyCode: 53, timestamp: 1.4))

        var iterator = monitor.events.makeAsyncIterator()
        let first = await iterator.next()
        let second = await iterator.next()
        XCTAssertEqual(first, .humanTakeover)
        XCTAssertEqual(second, .hardKillSwitch)
        monitor.stop()
    }

    func testStartIsIdempotentAndStopTearsDown() throws {
        let fake = FakeTapProvider()
        let monitor = InterruptMonitor(provider: fake)
        try monitor.start()
        try monitor.start()
        XCTAssertEqual(fake.startCount, 1)
        monitor.stop()
        XCTAssertEqual(fake.stopCount, 1)
        XCTAssertFalse(fake.hasHandler)
        XCTAssertFalse(monitor.isRunning)
        monitor.stop()
        XCTAssertEqual(fake.stopCount, 1)
    }

    func testRestartResetsStateMachine() async throws {
        let fake = FakeTapProvider()
        let monitor = InterruptMonitor(provider: fake)
        try monitor.start()
        fake.emit(RawInputEvent(kind: .keyDown, keyCode: 53, timestamp: 1))
        monitor.stop()
        try monitor.start()
        fake.emit(RawInputEvent(kind: .keyDown, keyCode: 53, timestamp: 1.2))   // would kill if state leaked
        fake.emit(RawInputEvent(kind: .leftMouseDown))
        var iterator = monitor.events.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, .humanTakeover)
        monitor.stop()
    }

    func testResetClearsAnchor() async throws {
        let fake = FakeTapProvider()
        let monitor = InterruptMonitor(provider: fake)
        try monitor.start()
        fake.emit(RawInputEvent(kind: .mouseMoved, location: Point(x: 0, y: 0)))
        monitor.reset()
        fake.emit(RawInputEvent(kind: .mouseMoved, location: Point(x: 500, y: 500)))   // new anchor, no event
        fake.emit(RawInputEvent(kind: .rightMouseDown))
        var iterator = monitor.events.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, .humanTakeover)
        monitor.stop()
    }
}
