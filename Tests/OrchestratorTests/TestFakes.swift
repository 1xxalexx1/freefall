import Foundation
import FreefallCore
import Safety
import Perception
import Control
import Overlay
import Backends
import Orchestrator

enum RecordedInputEvent: Sendable, Equatable {
    case moveMouse(Point)
    case mouseButton(ButtonAction, MouseButton, Int, Point)
    case dragMouse(Point, MouseButton)
    case keyEvent(UInt16, Bool, KeyModifiers, String?)
    case scroll(Double, Double, Point)
}

final class FakeEventPoster: EventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [RecordedInputEvent] = []

    var events: [RecordedInputEvent] {
        lock.withLock { _events }
    }

    func reset() {
        lock.withLock { _events.removeAll() }
    }

    func moveMouse(to point: Point) {
        lock.withLock { _events.append(.moveMouse(point)) }
    }

    func mouseButton(_ action: ButtonAction, button: MouseButton, clickState: Int, at point: Point) {
        lock.withLock { _events.append(.mouseButton(action, button, clickState, point)) }
    }

    func dragMouse(to point: Point, button: MouseButton) {
        lock.withLock { _events.append(.dragMouse(point, button)) }
    }

    func keyEvent(keyCode: UInt16, down: Bool, flags: KeyModifiers, unicode: String?) {
        lock.withLock { _events.append(.keyEvent(keyCode, down, flags, unicode)) }
    }

    func scroll(dx: Double, dy: Double, at point: Point) {
        lock.withLock { _events.append(.scroll(dx, dy, point)) }
    }

    var typedText: String {
        events.compactMap { event in
            if case .keyEvent(_, true, _, let unicode) = event { return unicode }
            return nil
        }.joined()
    }
}

final class FakeAppFocuser: AppFocusing, @unchecked Sendable {
    private let lock = NSLock()
    private var _focusedHistory: [String] = []
    private var _frontmost: FrontmostApp?
    private var _failingApps: Set<String> = []

    init(frontmost: FrontmostApp? = FrontmostApp(name: "Safari", bundleID: "com.apple.Safari"),
         failingApps: Set<String> = []) {
        self._frontmost = frontmost
        self._failingApps = Set(failingApps.map { $0.lowercased() })
    }

    var focusedHistory: [String] {
        lock.withLock { _focusedHistory }
    }

    func setFrontmost(_ app: FrontmostApp?) {
        lock.withLock { _frontmost = app }
    }

    func setFailingApps(_ apps: Set<String>) {
        lock.withLock { _failingApps = Set(apps.map { $0.lowercased() }) }
    }

    func focus(bundleIDOrName: String) async -> Bool {
        lock.withLock {
            _focusedHistory.append(bundleIDOrName)
            if _failingApps.contains(bundleIDOrName.lowercased()) {
                return false
            }
            _frontmost = FrontmostApp(name: bundleIDOrName, bundleID: bundleIDOrName)
            return true
        }
    }

    func frontmostApp() -> FrontmostApp? {
        lock.withLock { _frontmost }
    }
}

final class InstantSleeper: Sleeping, @unchecked Sendable {
    private let lock = NSLock()
    private var clockMs: Double = 0
    private let realDelayNs: UInt64

    init(realDelayMs: Int = 0) {
        self.realDelayNs = UInt64(max(0, realDelayMs)) * 1_000_000
    }

    func sleep(ms: Int) async {
        lock.withLock { clockMs += Double(max(0, ms)) }
        if realDelayNs > 0 {
            try? await Task.sleep(nanoseconds: realDelayNs)
        } else {
            await Task.yield()
        }
    }

    func nowMs() -> Double {
        lock.withLock { clockMs }
    }
}

final class MutablePerceptionProvider: PerceptionProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Observation]
    private var fallback: Observation
    private var _lastRequest: ObserveRequest?
    var lastRequest: ObserveRequest? { lock.withLock { _lastRequest } }

    init(observation: Observation, queue: [Observation] = []) {
        self.fallback = observation
        self.queue = queue
    }

    func setObservation(_ obs: Observation) {
        lock.withLock {
            self.fallback = obs
            self.queue.removeAll()
        }
    }

    func enqueue(_ obs: Observation) {
        lock.withLock { queue.append(obs) }
    }

    func observe(_ request: ObserveRequest, previous: PerceptionState?) async -> Observation {
        lock.withLock {
            _lastRequest = request
            if !queue.isEmpty {
                return queue.removeFirst()
            }
            return fallback
        }
    }
}

/// Polls until a condition holds or timeout elapses.
func waitUntil(timeoutMs: Int = 2000, pollMs: Int = 10, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(pollMs))
    }
    return await condition()
}
