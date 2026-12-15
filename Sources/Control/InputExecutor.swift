import Foundation
import FreefallCore

public struct InputExecutorConfig: Sendable, Equatable {
    /// How long expect_focused_app / expect_ax_element are polled before failing.
    public var assertionTimeoutMs: Int = 1500
    public var assertionPollMs: Int = 15
    /// Pause between typed characters / key presses in `.human` mode only.
    /// `.instant` and `.fast` post characters back to back with no sleep.
    public var keyIntervalMs: Int = 1
    /// Long sleeps are sliced so cancellation stays responsive.
    public var sleepSliceMs: Int = 50
    public var maxClicks: Int = 3
    public init() {}
}

/// Executes `act_batch` steps through injectable OS seams.
///
/// Result semantics: `completed` counts steps that finished *including* their assertion.
/// `failedStep` is the 0-based index of the step that failed, was rejected, or was interrupted
/// (always equal to `completed` when set). Cancel is checked before every step, between
/// animation frames, between typed characters and between key presses.
public actor InputExecutor {
    /// Freefall's own bundle ID. Keystrokes are refused while it is frontmost so the agent never types into its own HUD.
    public static let selfBundleID = "dev.freefall.app"
    public static let selfFocusMessage = "Freefall HUD is frontmost; focus the target app first"

    private enum Outcome { case done, failed(String), cancelled }

    private let poster: any EventPosting
    private let focuser: any AppFocusing
    private let resolver: any AXElementResolving
    private let sleeper: any Sleeping
    private let config: InputExecutorConfig

    public init(poster: any EventPosting, focuser: any AppFocusing, resolver: any AXElementResolving,
                sleeper: any Sleeping = SystemSleeper(), config: InputExecutorConfig = InputExecutorConfig()) {
        self.poster = poster; self.focuser = focuser; self.resolver = resolver
        self.sleeper = sleeper; self.config = config
    }

    public func execute(_ batch: ActionBatchRequest, cursorSpeed: CursorSpeed = .fast,
                        isCancelled: @escaping @Sendable () -> Bool) async -> ActionBatchResult {
        let speed = batch.cursorSpeed ?? cursorSpeed
        let total = batch.steps.count
        for (index, step) in batch.steps.enumerated() {
            if isCancelled() { return interrupted(index, total) }
            var outcome = await run(step, speed: speed, isCancelled: isCancelled)
            if case .done = outcome, let assertion = step.assertion {
                outcome = await check(assertion, isCancelled: isCancelled)
            }
            switch outcome {
            case .done: continue
            case .cancelled: return interrupted(index, total)
            case .failed(let why):
                return ActionBatchResult(completed: index, total: total, failedStep: index,
                                         message: "Step \(index + 1)/\(total) (\(step.actionName)) failed: \(why). Completed \(index)/\(total).")
            }
        }
        return ActionBatchResult(completed: total, total: total, failedStep: nil, message: "Completed \(total)/\(total) steps.")
    }

    private func interrupted(_ index: Int, _ total: Int) -> ActionBatchResult {
        ActionBatchResult(completed: index, total: total, failedStep: index,
                          message: "Interrupted before step \(index + 1)/\(total) finished. Completed \(index)/\(total).")
    }

    // MARK: Steps

    private func run(_ step: ActionStep, speed: CursorSpeed, isCancelled: @escaping @Sendable () -> Bool) async -> Outcome {
        switch step {
        case .clickElement(let id, let button, let clicks, _):
            guard let frame = resolver.currentFrame(ofElementID: id) else {
                return .failed("element '\(id)' no longer exists; observe again for fresh ids")
            }
            return await click(at: frame.center, button: button, clicks: clicks, speed: speed, isCancelled: isCancelled)
        case .clickXY(let x, let y, let button, let clicks, _):
            return await click(at: Point(x: x, y: y), button: button, clicks: clicks, speed: speed, isCancelled: isCancelled)
        case .drag(let from, let to, _):
            return await drag(from: from, to: to, speed: speed, isCancelled: isCancelled)
        case .typeText(let text, let submit, _):
            if selfIsFrontmost() { return .failed(Self.selfFocusMessage) }
            return await type(text, submit: submit, speed: speed, isCancelled: isCancelled)
        case .hotkey(let keys, _):
            if selfIsFrontmost() { return .failed(Self.selfFocusMessage) }
            return await hotkey(keys, isCancelled: isCancelled)
        case .scroll(let dx, let dy, let at, _):
            return await scroll(dx: dx, dy: dy, at: at, speed: speed, isCancelled: isCancelled)
        case .focusApp(let name, _):
            return await focuser.focus(bundleIDOrName: name) ? .done : .failed("could not bring '\(name)' to the front")
        case .wait(let ms, _):
            return await cancellableSleep(ms: ms, isCancelled: isCancelled) ? .done : .cancelled
        }
    }

    private func selfIsFrontmost() -> Bool {
        focuser.frontmostApp()?.bundleID == Self.selfBundleID
    }

    /// Returns false if cancelled.
    private func cancellableSleep(ms: Int, isCancelled: @Sendable () -> Bool) async -> Bool {
        var remaining = max(0, ms)
        while remaining > 0 {
            if isCancelled() { return false }
            let slice = min(remaining, max(1, config.sleepSliceMs))
            await sleeper.sleep(ms: slice)
            remaining -= slice
        }
        return !isCancelled()
    }

    private func moveTo(_ target: Point, speed: CursorSpeed, isCancelled: @Sendable () -> Bool) async -> Bool {
        let start = resolver.currentMouseLocation()
        let r = await CursorAnimator.animate(from: start, to: target, speed: speed, poster: poster,
                                             sleeper: sleeper, isCancelled: isCancelled)
        return r.completed
    }

    private func click(at target: Point, button: MouseButton, clicks: Int, speed: CursorSpeed,
                       isCancelled: @Sendable () -> Bool) async -> Outcome {
        guard await moveTo(target, speed: speed, isCancelled: isCancelled) else { return .cancelled }
        let n = min(max(1, clicks), config.maxClicks)
        for i in 1...n {
            if isCancelled() { return .cancelled }
            // down/up are posted back to back, so a button is never held across a cancel check.
            poster.mouseButton(.down, button: button, clickState: i, at: target)
            poster.mouseButton(.up, button: button, clickState: i, at: target)
        }
        return .done
    }

    private func drag(from: Point, to: Point, speed: CursorSpeed, isCancelled: @Sendable () -> Bool) async -> Outcome {
        guard await moveTo(from, speed: speed, isCancelled: isCancelled) else { return .cancelled }
        if isCancelled() { return .cancelled }
        poster.mouseButton(.down, button: .left, clickState: 1, at: from)
        await sleeper.sleep(ms: 20)
        let r = await CursorAnimator.animate(from: from, to: to, speed: speed, poster: poster, sleeper: sleeper,
                                             dragging: .left, isCancelled: isCancelled)
        // Always release, at the last posted location (also on cancel).
        poster.mouseButton(.up, button: .left, clickState: 1, at: r.location)
        return r.completed ? .done : .cancelled
    }

    /// Inter-key pause for `speed`: 0 (burst) for `.instant` / `.fast`, `keyIntervalMs` for `.human`.
    public nonisolated static func keyInterval(for speed: CursorSpeed, config: InputExecutorConfig) -> Int {
        speed == .human ? max(0, config.keyIntervalMs) : 0
    }

    private func type(_ text: String, submit: Bool, speed: CursorSpeed, isCancelled: @Sendable () -> Bool) async -> Outcome {
        let interval = Self.keyInterval(for: speed, config: config)
        for ch in text {
            if isCancelled() { return .cancelled }
            switch ch {
            case "\n", "\r", "\r\n": press(KeyMap.returnKeyCode, flags: [], unicode: nil)
            case "\t": press(KeyMap.tabKeyCode, flags: [], unicode: nil)
            default: press(0, flags: [], unicode: String(ch))
            }
            if interval > 0 { await sleeper.sleep(ms: interval) }
        }
        if submit {
            if isCancelled() { return .cancelled }
            press(KeyMap.returnKeyCode, flags: [], unicode: nil)
        }
        return .done
    }

    private func press(_ keyCode: UInt16, flags: KeyModifiers, unicode: String?) {
        poster.keyEvent(keyCode: keyCode, down: true, flags: flags, unicode: unicode)
        poster.keyEvent(keyCode: keyCode, down: false, flags: flags, unicode: unicode)
    }

    private func hotkey(_ keys: [String], isCancelled: @Sendable () -> Bool) async -> Outcome {
        guard !keys.isEmpty else { return .failed("hotkey needs at least one key") }
        var mods: [KeyMap.Modifier] = []
        var normal: [UInt16] = []
        for name in keys {
            if let m = KeyMap.modifier(for: name) { mods.append(m) }
            else if let code = KeyMap.keyCode(for: name) { normal.append(code) }
            else { return .failed("unknown key name '\(name)'") }
        }
        var held: [KeyMap.Modifier] = []
        var flags: KeyModifiers = []
        var outcome = Outcome.done
        for m in mods {
            if isCancelled() { outcome = .cancelled; break }
            flags.insert(m.flag)
            poster.keyEvent(keyCode: m.keyCode, down: true, flags: flags, unicode: nil)
            held.append(m)
        }
        if case .done = outcome {
            for code in normal {
                if isCancelled() { outcome = .cancelled; break }
                press(code, flags: flags, unicode: nil)
                await sleeper.sleep(ms: config.keyIntervalMs)
            }
        }
        // Release modifiers in reverse order, always.
        for m in held.reversed() {
            flags.remove(m.flag)
            poster.keyEvent(keyCode: m.keyCode, down: false, flags: flags, unicode: nil)
        }
        return outcome
    }

    private func scroll(dx: Double, dy: Double, at: Point?, speed: CursorSpeed,
                        isCancelled: @Sendable () -> Bool) async -> Outcome {
        let target = at ?? resolver.currentMouseLocation()
        if at != nil, !(await moveTo(target, speed: speed, isCancelled: isCancelled)) { return .cancelled }
        if isCancelled() { return .cancelled }
        poster.scroll(dx: dx, dy: dy, at: target)
        return .done
    }

    // MARK: Assertions

    private func check(_ a: ActionAssertion, isCancelled: @Sendable () -> Bool) async -> Outcome {
        if let settle = a.waitForChangeMs, settle > 0 {
            if !(await cancellableSleep(ms: settle, isCancelled: isCancelled)) { return .cancelled }
        }
        if let app = a.expectFocusedApp {
            let ok = await poll(isCancelled: isCancelled) { self.focusedMatches(app) }
            switch ok {
            case .some(true): break
            case .some(false): return .failed("expected focused app '\(app)' but frontmost is '\(focuser.frontmostApp()?.name ?? "none")'")
            case .none: return .cancelled
            }
        }
        if let id = a.expectAXElement {
            let ok = await poll(isCancelled: isCancelled) { self.resolver.elementExists(id: id) }
            switch ok {
            case .some(true): break
            case .some(false): return .failed("expected AX element '\(id)' did not appear within \(config.assertionTimeoutMs)ms")
            case .none: return .cancelled
            }
        }
        return .done
    }

    private nonisolated func focusedMatches(_ query: String) -> Bool {
        guard let front = focuser.frontmostApp() else { return false }
        return front.bundleID == query || front.name.caseInsensitiveCompare(query) == .orderedSame
    }

    /// true = condition met, false = timed out, nil = cancelled.
    private func poll(isCancelled: @Sendable () -> Bool, _ condition: @Sendable () -> Bool) async -> Bool? {
        let deadline = sleeper.nowMs() + Double(config.assertionTimeoutMs)
        while true {
            if isCancelled() { return nil }
            if condition() { return true }
            if sleeper.nowMs() >= deadline { return false }
            await sleeper.sleep(ms: max(1, config.assertionPollMs))
        }
    }
}
