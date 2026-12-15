import Testing
import Foundation
import FreefallCore
@testable import Control

private struct Rig {
    let poster = RecordingEventPoster()
    let focuser = FakeFocuser()
    let resolver = FakeResolver()
    let sleeper = VirtualSleeper()
    let exec: InputExecutor
    init() {
        resolver.clock = sleeper
        exec = InputExecutor(poster: poster, focuser: focuser, resolver: resolver, sleeper: sleeper)
    }
    func run(_ steps: [ActionStep], speed: CursorSpeed = .instant,
             cancel: @escaping @Sendable () -> Bool = { false }) async throws -> ActionBatchResult {
        await exec.execute(try ActionBatchRequest(steps: steps), cursorSpeed: speed, isCancelled: cancel)
    }
}

@Suite struct InputExecutorTests {
    @Test func clickXYEmitsMoveDownUp() async throws {
        let r = Rig()
        let res = try await r.run([.clickXY(x: 100, y: 50)])
        #expect(res == ActionBatchResult(completed: 1, total: 1, failedStep: nil, message: res.message))
        let p = Point(x: 100, y: 50)
        #expect(r.poster.events == [.move(p), .button(.down, .left, clickState: 1, p), .button(.up, .left, clickState: 1, p)])
    }
    @Test func doubleRightClickUsesClickStates() async throws {
        let r = Rig()
        _ = try await r.run([.clickXY(x: 1, y: 2, button: .right, clicks: 2)])
        let p = Point(x: 1, y: 2)
        #expect(r.poster.events.dropFirst() == [.button(.down, .right, clickState: 1, p), .button(.up, .right, clickState: 1, p),
                                                .button(.down, .right, clickState: 2, p), .button(.up, .right, clickState: 2, p)][...])
    }
    @Test func clickElementResolvesLiveFrameEachExecution() async throws {
        let r = Rig()
        r.resolver.frames.with { $0["e1"] = Rect(x: 0, y: 0, width: 100, height: 40) }
        _ = try await r.run([.clickElement(id: "e1")])
        r.resolver.frames.with { $0["e1"] = Rect(x: 200, y: 300, width: 100, height: 40) }
        _ = try await r.run([.clickElement(id: "e1")])
        let downs = r.poster.events.compactMap { e -> Point? in if case .button(.down, _, _, let p) = e { p } else { nil } }
        #expect(downs == [Point(x: 50, y: 20), Point(x: 250, y: 320)])
    }
    @Test func missingElementFailsWithClearMessage() async throws {
        let r = Rig()
        let res = try await r.run([.clickElement(id: "ghost")])
        #expect(res.completed == 0 && res.failedStep == 0)
        #expect(res.message.contains("ghost") && res.message.contains("no longer exists"))
        #expect(r.poster.events.isEmpty)
    }
    @Test func dragHoldsButtonAndReleasesAtTarget() async throws {
        let r = Rig()
        let a = Point(x: 10, y: 10), b = Point(x: 200, y: 100)
        _ = try await r.run([.drag(from: a, to: b)], speed: .fast)
        let ev = r.poster.events
        let downIdx = try #require(ev.firstIndex(of: .button(.down, .left, clickState: 1, a)))
        #expect(ev[downIdx - 1] == .move(a))
        #expect(ev.last == .button(.up, .left, clickState: 1, b))
        let mid = ev[(downIdx + 1)..<(ev.count - 1)]
        #expect(!mid.isEmpty && mid.allSatisfy { if case .drag(_, .left) = $0 { true } else { false } })
    }
    @Test func typeTextUnicodePerCharacter() async throws {
        let r = Rig()
        _ = try await r.run([.typeText(text: "héllo 世界")])
        let downs = r.poster.events.compactMap { e -> String? in if case .key(_, true, _, let u) = e { u } else { nil } }
        #expect(downs == ["h", "é", "l", "l", "o", " ", "世", "界"])
        #expect(r.poster.events.count == downs.count * 2)
    }
    @Test func typeTextSubmitPressesReturnAndNewlineIsReturn() async throws {
        let r = Rig()
        _ = try await r.run([.typeText(text: "a\nb", submit: true)])
        let downs = r.poster.events.compactMap { e -> UInt16? in if case .key(let k, true, _, _) = e { k } else { nil } }
        #expect(downs == [0, 36, 0, 36])
    }
    @Test func hotkeyPressesModifiersThenKeyThenReleasesInReverse() async throws {
        let r = Rig()
        _ = try await r.run([.hotkey(keys: ["cmd", "shift", "t"])])
        #expect(r.poster.events == [
            .key(55, down: true, [.command], nil), .key(56, down: true, [.command, .shift], nil),
            .key(17, down: true, [.command, .shift], nil), .key(17, down: false, [.command, .shift], nil),
            .key(56, down: false, [.command], nil), .key(55, down: false, [], nil)])
    }
    @Test func hotkeySingleReturn() async throws {
        let r = Rig()
        _ = try await r.run([.hotkey(keys: ["return"])])
        #expect(r.poster.events == [.key(36, down: true, [], nil), .key(36, down: false, [], nil)])
    }
    @Test func unknownHotkeyFailsBeforePostingAnything() async throws {
        let r = Rig()
        let res = try await r.run([.hotkey(keys: ["cmd", "banana"])])
        #expect(res.failedStep == 0 && res.message.contains("banana") && r.poster.events.isEmpty)
    }
    @Test func scrollAtMovesThenScrolls() async throws {
        let r = Rig()
        _ = try await r.run([.scroll(dx: 0, dy: -120, at: Point(x: 30, y: 40))])
        #expect(r.poster.events == [.move(Point(x: 30, y: 40)), .scroll(0, -120, Point(x: 30, y: 40))])
    }
    @Test func scrollWithoutAtUsesCurrentMouse() async throws {
        let r = Rig()
        r.resolver.mouse.with { $0 = Point(x: 7, y: 8) }
        _ = try await r.run([.scroll(dx: 5, dy: 0)])
        #expect(r.poster.events == [.scroll(5, 0, Point(x: 7, y: 8))])
    }
    @Test func focusAppAndFailure() async throws {
        let r = Rig()
        let ok = try await r.run([.focusApp(bundleIDOrName: "Safari")])
        #expect(ok.failedStep == nil && r.focuser.focusCalls.with { $0 } == ["Safari"])
        r.focuser.focusResult = false
        let bad = try await r.run([.focusApp(bundleIDOrName: "Nope")])
        #expect(bad.failedStep == 0 && bad.message.contains("Nope"))
    }
    @Test func waitSleepsVirtualTimeAndPostsNothing() async throws {
        let r = Rig()
        let res = try await r.run([.wait(ms: 230)])
        #expect(res.failedStep == nil && r.sleeper.nowMs() == 230 && r.poster.events.isEmpty)
    }

    // MARK: assertions

    @Test func assertionFailureAbortsWithCompleted2of4() async throws {
        let r = Rig()
        r.focuser.front.with { $0 = FrontmostApp(name: "Finder", bundleID: "com.apple.finder") }
        let steps: [ActionStep] = [
            .wait(ms: 1), .wait(ms: 1),
            .wait(ms: 1, assertion: ActionAssertion(expectFocusedApp: "Safari")),
            .clickXY(x: 1, y: 1)]
        let res = try await r.run(steps)
        #expect(res.completed == 2 && res.total == 4 && res.failedStep == 2)
        #expect(res.message.contains("Safari") && res.message.contains("Finder"))
        #expect(r.poster.events.isEmpty)
    }
    @Test func focusedAppMatchesBundleIDOrCaseInsensitiveName() async throws {
        let r = Rig()
        r.focuser.front.with { $0 = FrontmostApp(name: "Safari", bundleID: "com.apple.Safari") }
        for key in ["com.apple.Safari", "safari"] {
            let res = try await r.run([.wait(ms: 0, assertion: ActionAssertion(expectFocusedApp: key))])
            #expect(res.failedStep == nil)
        }
    }
    @Test func axElementAssertionPollsUntilItAppears() async throws {
        let r = Rig()
        r.resolver.appearAt.with { $0["late"] = 400 }
        let res = try await r.run([.wait(ms: 0, assertion: ActionAssertion(expectAXElement: "late"))])
        #expect(res.failedStep == nil && r.sleeper.nowMs() >= 400)
    }
    @Test func axElementAssertionTimesOut() async throws {
        let r = Rig()
        let res = try await r.run([.wait(ms: 0, assertion: ActionAssertion(expectAXElement: "never"))])
        #expect(res.completed == 0 && res.failedStep == 0 && res.message.contains("never"))
        #expect(r.sleeper.nowMs() >= 1500)
    }
    @Test func waitForChangeIsSettleDelay() async throws {
        let r = Rig()
        let res = try await r.run([.focusApp(bundleIDOrName: "X", assertion: ActionAssertion(waitForChangeMs: 300))])
        #expect(res.failedStep == nil && r.sleeper.nowMs() == 300)
    }

    // MARK: cancellation

    @Test func cancelBeforeFirstStepReportsZero() async throws {
        let r = Rig()
        let res = try await r.run([.clickXY(x: 1, y: 1), .clickXY(x: 2, y: 2)], cancel: { true })
        #expect(res.completed == 0 && res.total == 2 && res.failedStep == 0 && r.poster.events.isEmpty)
    }
    @Test func cancelBetweenStepsReportsExactProgress() async throws {
        let r = Rig()
        let flag = Locked(false)
        // Cancel as soon as the first click's mouse-up lands.
        r.poster.onEvent = { e, _ in if case .button(.up, _, _, _) = e { flag.with { $0 = true } } }
        let res = try await r.run([.clickXY(x: 1, y: 1), .clickXY(x: 2, y: 2), .clickXY(x: 3, y: 3)], cancel: { flag.with { $0 } })
        #expect(res.completed == 1 && res.total == 3 && res.failedStep == 1)
        #expect(!r.poster.events.contains(.move(Point(x: 2, y: 2))))
    }
    @Test func cancelMidDragStillReleasesButton() async throws {
        let r = Rig()
        let flag = Locked(false)
        r.poster.onEvent = { e, _ in if case .drag = e { flag.with { $0 = true } } }
        let res = try await r.run([.drag(from: Point(x: 0, y: 0), to: Point(x: 500, y: 500))], speed: .human, cancel: { flag.with { $0 } })
        #expect(res.completed == 0 && res.failedStep == 0)
        let ev = r.poster.events
        let downs = ev.filter { if case .button(.down, _, _, _) = $0 { true } else { false } }.count
        let ups = ev.filter { if case .button(.up, _, _, _) = $0 { true } else { false } }.count
        #expect(downs == 1 && ups == 1)
        if case .button(.up, _, _, let at)? = ev.last, case .drag(let lastDrag, _)? = ev.dropLast().last { #expect(at == lastDrag) }
        else { Issue.record("expected final mouse-up after last drag frame") }
    }
    @Test func cancelMidHotkeyReleasesModifiers() async throws {
        let r = Rig()
        let flag = Locked(false)
        // Cancel right after the shift modifier goes down (before the letter).
        r.poster.onEvent = { e, _ in if case .key(56, true, _, _) = e { flag.with { $0 = true } } }
        let res = try await r.run([.hotkey(keys: ["cmd", "shift", "t"])], cancel: { flag.with { $0 } })
        #expect(res.completed == 0 && res.failedStep == 0)
        #expect(r.poster.events == [
            .key(55, down: true, [.command], nil), .key(56, down: true, [.command, .shift], nil),
            .key(56, down: false, [.command], nil), .key(55, down: false, [], nil)])
    }
    @Test func cancelMidTypeStopsBetweenCharacters() async throws {
        let r = Rig()
        let count = Locked(0)
        r.poster.onEvent = { e, _ in if case .key(_, false, _, _) = e { count.with { $0 += 1 } } }
        let res = try await r.run([.typeText(text: "abcdef")], cancel: { count.with { $0 } >= 2 })
        #expect(res.completed == 0 && res.failedStep == 0)
        #expect(r.poster.events.count == 4)
    }
    @Test func batchCursorSpeedOverridesDefault() async throws {
        let r = Rig()
        let batch = try ActionBatchRequest(steps: [.clickXY(x: 400, y: 400)], cursorSpeed: .instant)
        _ = await r.exec.execute(batch, cursorSpeed: .human, isCancelled: { false })
        #expect(r.poster.events.count == 3)
    }
    // MARK: self-focus guard

    @Test func typeTextRefusedWhileFreefallIsFrontmost() async throws {
        let r = Rig()
        r.focuser.front.with { $0 = FrontmostApp(name: "Freefall", bundleID: "dev.freefall.app") }
        let res = try await r.run([.typeText(text: "open safari")])
        #expect(res.completed == 0 && res.failedStep == 0)
        #expect(res.message.contains("Freefall HUD is frontmost; focus the target app first"))
        #expect(r.poster.events.isEmpty)
    }
    @Test func hotkeyRefusedWhileFreefallIsFrontmost() async throws {
        let r = Rig()
        r.focuser.front.with { $0 = FrontmostApp(name: "Freefall", bundleID: InputExecutor.selfBundleID) }
        let res = try await r.run([.clickXY(x: 5, y: 5), .hotkey(keys: ["return"])])
        #expect(res.completed == 1 && res.failedStep == 1 && res.message.contains(InputExecutor.selfFocusMessage))
        #expect(!r.poster.events.contains { if case .key = $0 { true } else { false } })
    }
    @Test func focusingTargetAppThenTypingPassesGuard() async throws {
        let r = Rig()
        r.focuser.front.with { $0 = FrontmostApp(name: "Freefall", bundleID: "dev.freefall.app") }
        let res = try await r.run([.focusApp(bundleIDOrName: "Safari"), .typeText(text: "ok")])
        #expect(res.failedStep == nil && res.completed == 2)
    }

    // MARK: speed

    @Test func burstTypingInInstantModeDoesNotSleep() async throws {
        let r = Rig()
        _ = try await r.run([.typeText(text: String(repeating: "a", count: 60))], speed: .instant)
        #expect(r.sleeper.nowMs() == 0)
        #expect(r.poster.events.count == 120)
    }
    @Test func burstTypingInFastModeDoesNotSleep() async throws {
        let r = Rig()
        _ = try await r.run([.typeText(text: String(repeating: "a", count: 60))], speed: .fast)
        #expect(r.sleeper.nowMs() == 0)
    }
    @Test func humanTypingKeeps1msBetweenCharacters() async throws {
        let r = Rig()
        _ = try await r.run([.typeText(text: String(repeating: "a", count: 40))], speed: .human)
        #expect(r.sleeper.nowMs() == 40)
    }
    @Test func keyIntervalPerSpeed() {
        let c = InputExecutorConfig()
        #expect(InputExecutor.keyInterval(for: .instant, config: c) == 0)
        #expect(InputExecutor.keyInterval(for: .fast, config: c) == 0)
        #expect(InputExecutor.keyInterval(for: .human, config: c) == 1)
    }
    @Test func assertionPollIs15ms() {
        #expect(InputExecutorConfig().assertionPollMs == 15)
        #expect(InputExecutorConfig().keyIntervalMs <= 1)
    }

    @Test func fullBatchSucceeds() async throws {
        let r = Rig()
        r.resolver.frames.with { $0["b"] = Rect(x: 0, y: 0, width: 10, height: 10) }
        let steps: [ActionStep] = [.focusApp(bundleIDOrName: "Safari"), .hotkey(keys: ["cmd", "l"]), .typeText(text: "x", submit: true),
                                   .clickElement(id: "b"), .scroll(dx: 0, dy: 1), .wait(ms: 5)]
        let res = try await r.run(steps)
        #expect(res.completed == 6 && res.total == 6 && res.failedStep == nil)
    }
}
