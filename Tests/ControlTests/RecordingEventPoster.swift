import Foundation
import FreefallCore
@testable import Control

enum PostedEvent: Equatable {
    case move(Point)
    case button(ButtonAction, MouseButton, clickState: Int, Point)
    case drag(Point, MouseButton)
    case key(UInt16, down: Bool, KeyModifiers, String?)
    case scroll(Double, Double, Point)
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func with<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&value) }
}

/// Test fake: records events and enforces that tagging is the poster's job (real tagging is tested on CGEventPoster).
final class RecordingEventPoster: EventPosting, @unchecked Sendable {
    private let store = Locked<[PostedEvent]>([])
    /// Called after each event is recorded (used to trigger cancellation mid-batch).
    var onEvent: (@Sendable (PostedEvent, Int) -> Void)?
    var events: [PostedEvent] { store.with { $0 } }

    private func record(_ e: PostedEvent) {
        let n = store.with { $0.append(e); return $0.count }
        onEvent?(e, n)
    }
    func moveMouse(to p: Point) { record(.move(p)) }
    func mouseButton(_ a: ButtonAction, button: MouseButton, clickState: Int, at p: Point) { record(.button(a, button, clickState: clickState, p)) }
    func dragMouse(to p: Point, button: MouseButton) { record(.drag(p, button)) }
    func keyEvent(keyCode: UInt16, down: Bool, flags: KeyModifiers, unicode: String?) { record(.key(keyCode, down: down, flags, unicode)) }
    func scroll(dx: Double, dy: Double, at p: Point) { record(.scroll(dx, dy, p)) }
}

final class FakeFocuser: AppFocusing, @unchecked Sendable {
    let front = Locked<FrontmostApp?>(nil)
    let focusCalls = Locked<[String]>([])
    var focusResult = true
    func focus(bundleIDOrName: String) async -> Bool {
        focusCalls.with { $0.append(bundleIDOrName) }
        if focusResult { front.with { $0 = FrontmostApp(name: bundleIDOrName, bundleID: nil) } }
        return focusResult
    }
    func frontmostApp() -> FrontmostApp? { front.with { $0 } }
}

final class FakeResolver: AXElementResolving, @unchecked Sendable {
    let frames = Locked<[String: Rect]>([:])
    let mouse = Locked<Point>(Point(x: 0, y: 0))
    /// Elements that start existing once virtual time passes this ms mark.
    let appearAt = Locked<[String: Double]>([:])
    var clock: VirtualSleeper?
    func currentFrame(ofElementID id: String) -> Rect? { frames.with { $0[id] } }
    func elementExists(id: String) -> Bool {
        if frames.with({ $0[id] != nil }) { return true }
        if let t = appearAt.with({ $0[id] }), let c = clock { return c.nowMs() >= t }
        return false
    }
    func currentMouseLocation() -> Point { mouse.with { $0 } }
}

/// Virtual clock: sleep advances time instantly.
final class VirtualSleeper: Sleeping, @unchecked Sendable {
    private let t = Locked<Double>(0)
    func sleep(ms: Int) async { t.with { $0 += Double(ms) } }
    func nowMs() -> Double { t.with { $0 } }
}
