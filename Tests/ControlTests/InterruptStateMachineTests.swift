import XCTest
import FreefallCore
@testable import Control

final class InterruptStateMachineTests: XCTestCase {
    private func move(_ x: Double, _ y: Double, ud: Int64 = 0, t: Double = 0) -> RawInputEvent {
        RawInputEvent(kind: .mouseMoved, location: Point(x: x, y: y), userData: ud, timestamp: t)
    }
    private func key(_ code: Int, t: Double, ud: Int64 = 0) -> RawInputEvent {
        RawInputEvent(kind: .keyDown, keyCode: code, userData: ud, timestamp: t)
    }

    func testSyntheticEventsAreIgnoredForEveryKind() {
        var m = InterruptStateMachine()
        let tag = SyntheticEventTag.value
        XCTAssertNil(m.process(move(0, 0, ud: tag)))
        XCTAssertNil(m.process(move(500, 500, ud: tag)))
        XCTAssertNil(m.process(RawInputEvent(kind: .leftMouseDown, userData: tag)))
        XCTAssertNil(m.process(RawInputEvent(kind: .rightMouseDown, userData: tag)))
        XCTAssertNil(m.process(key(53, t: 0, ud: tag)))
        XCTAssertNil(m.process(key(53, t: 0.1, ud: tag)))
    }

    func testSyntheticMoveDoesNotSetAnchor() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(move(0, 0, ud: SyntheticEventTag.value)))
        XCTAssertNil(m.process(move(100, 100)))   // first real move becomes anchor
        XCTAssertNil(m.process(move(103, 100)))   // 3px from anchor
    }

    func testSyntheticEscDoesNotCountTowardsKill() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(key(53, t: 0)))
        XCTAssertNil(m.process(key(53, t: 0.2, ud: SyntheticEventTag.value)))
        XCTAssertEqual(m.process(key(53, t: 0.4)), .hardKillSwitch)
    }

    func testFirstMoveOnlyAnchors() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(move(900, 900)))
    }

    func testMoveWithinDeadzoneIgnored() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(move(100, 100)))
        XCTAssertNil(m.process(move(104, 100)))
        XCTAssertNil(m.process(move(100, 106)))   // exactly 6px: still inside
        XCTAssertNil(m.process(move(104, 104)))   // ~5.66px
    }

    func testMoveBeyondDeadzoneTakesOver() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(move(100, 100)))
        XCTAssertEqual(m.process(move(107, 100)), .humanTakeover)
    }

    func testDriftAccumulatesAgainstAnchor() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(move(0, 0)))
        for x in 1...6 { XCTAssertNil(m.process(move(Double(x), 0))) }
        XCTAssertEqual(m.process(move(7, 0)), .humanTakeover)
    }

    func testTakeoverKeepsReportingUntilReset() {
        var m = InterruptStateMachine()
        _ = m.process(move(0, 0))
        XCTAssertEqual(m.process(move(50, 0)), .humanTakeover)
        XCTAssertEqual(m.process(move(60, 0)), .humanTakeover)
        m.reset()
        XCTAssertNil(m.process(move(60, 0)))   // new anchor
        XCTAssertNil(m.process(move(62, 0)))
    }

    func testMouseDownsTakeOverImmediately() {
        var m = InterruptStateMachine()
        XCTAssertEqual(m.process(RawInputEvent(kind: .leftMouseDown)), .humanTakeover)
        XCTAssertEqual(m.process(RawInputEvent(kind: .rightMouseDown)), .humanTakeover)
    }

    func testDoubleEscUnderOneSecondKills() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(key(53, t: 10.0)))
        XCTAssertEqual(m.process(key(53, t: 10.999)), .hardKillSwitch)
    }

    func testEscGapOfExactlyOneSecondDoesNotKill() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(key(53, t: 10.0)))
        XCTAssertNil(m.process(key(53, t: 11.0)))
    }

    func testSlowSecondEscBecomesNewFirst() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(key(53, t: 0)))
        XCTAssertNil(m.process(key(53, t: 2.0)))
        XCTAssertEqual(m.process(key(53, t: 2.5)), .hardKillSwitch)
    }

    func testTripleEscKillsOnceThenStartsOver() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(key(53, t: 0)))
        XCTAssertEqual(m.process(key(53, t: 0.2)), .hardKillSwitch)
        XCTAssertNil(m.process(key(53, t: 0.4)))                      // new first
        XCTAssertEqual(m.process(key(53, t: 0.6)), .hardKillSwitch)   // pairs with it
    }

    func testOtherKeysAreNeutralToEscSequence() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(key(53, t: 0)))
        XCTAssertNil(m.process(key(0, t: 0.3)))   // 'a' neither breaks...
        XCTAssertEqual(m.process(key(53, t: 0.6)), .hardKillSwitch)
        // ...nor extends: the gap is Esc-to-Esc only.
        XCTAssertNil(m.process(key(53, t: 5.0)))
        XCTAssertNil(m.process(key(0, t: 5.9)))
        XCTAssertNil(m.process(key(53, t: 6.5)))  // 1.5s after first Esc -> new first
    }

    func testNonEscKeyAloneNeverInterrupts() {
        var m = InterruptStateMachine()
        XCTAssertNil(m.process(key(36, t: 0)))
        XCTAssertNil(m.process(key(36, t: 0.1)))
    }

    func testResetClearsEscSequence() {
        var m = InterruptStateMachine()
        _ = m.process(key(53, t: 0))
        m.reset()
        XCTAssertNil(m.process(key(53, t: 0.2)))
    }
}
