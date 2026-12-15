import CoreGraphics
import Foundation
import FreefallCore

/// OS boundary for the passive input tap. The real implementation owns a thread + runloop;
/// tests substitute a fake that calls `handler` directly.
public protocol EventTapProviding: Sendable {
    /// Starts delivering raw events to `handler` (called on an arbitrary thread). Throws if the tap cannot be created.
    func start(handler: @escaping @Sendable (RawInputEvent) -> Void) throws
    /// Tears everything down. Safe to call when not started.
    func stop()
}

public final class InterruptMonitor: @unchecked Sendable {
    public let events: AsyncStream<InterruptEvent>
    private let continuation: AsyncStream<InterruptEvent>.Continuation
    private let provider: any EventTapProviding
    private let lock = NSLock()
    private var machine: InterruptStateMachine
    private var running = false

    public init(provider: any EventTapProviding = SystemEventTapProvider(),
                stateMachine: InterruptStateMachine = InterruptStateMachine()) {
        self.provider = provider
        self.machine = stateMachine
        var c: AsyncStream<InterruptEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(16)) { c = $0 }
        self.continuation = c
    }

    deinit {
        provider.stop()
        continuation.finish()
    }

    public var isRunning: Bool { lock.withLock { running } }

    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        machine.reset()
        try provider.start { [weak self] raw in self?.handle(raw) }
        running = true
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        provider.stop()
        running = false
        machine.reset()
    }

    /// Clears deadzone anchor and Esc sequence (call after resuming from a takeover).
    public func reset() {
        lock.withLock { machine.reset() }
    }

    private func handle(_ raw: RawInputEvent) {
        let result: InterruptEvent? = lock.withLock { machine.process(raw) }
        if let result { continuation.yield(result) }
    }
}

// MARK: - System tap

private final class TapContext: @unchecked Sendable {
    let handler: @Sendable (RawInputEvent) -> Void
    var port: CFMachPort?
    init(handler: @escaping @Sendable (RawInputEvent) -> Void) { self.handler = handler }
}

private func interruptTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                  userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let context = Unmanaged<TapContext>.fromOpaque(userInfo).takeUnretainedValue()
    let kind: RawInputEvent.Kind
    switch type {
    case .mouseMoved: kind = .mouseMoved
    case .leftMouseDown: kind = .leftMouseDown
    case .rightMouseDown: kind = .rightMouseDown
    case .keyDown: kind = .keyDown
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        if let port = context.port { CGEvent.tapEnable(tap: port, enable: true) }
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
    let loc = event.location
    context.handler(RawInputEvent(
        kind: kind,
        location: Point(x: loc.x, y: loc.y),
        keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)),
        userData: event.getIntegerValueField(.eventSourceUserData),
        timestamp: Double(event.timestamp) / 1_000_000_000))
    return Unmanaged.passUnretained(event)
}

/// Passive (listenOnly) session-level CGEventTap on a dedicated thread.
public final class SystemEventTapProvider: EventTapProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var finished: DispatchSemaphore?
    private var stopBox: OutcomeBox?

    public init() {}

    public func start(handler: @escaping @Sendable (RawInputEvent) -> Void) throws {
        lock.lock()
        if thread != nil { lock.unlock(); return }
        lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let outcome = OutcomeBox()
        let t = Thread { [self] in
            let context = TapContext(handler: handler)
            let unmanaged = Unmanaged.passRetained(context)
            let mask: CGEventMask =
                (1 << CGEventType.mouseMoved.rawValue) |
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.rightMouseDown.rawValue) |
                (1 << CGEventType.keyDown.rawValue)
            guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                               options: .listenOnly, eventsOfInterest: mask,
                                               callback: interruptTapCallback,
                                               userInfo: unmanaged.toOpaque()) else {
                unmanaged.release()
                outcome.success = false
                ready.signal()
                done.signal()
                return
            }
            context.port = port
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            let loop = CFRunLoopGetCurrent()!
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            lock.withLock { runLoop = loop }
            outcome.success = true
            ready.signal()

            // Flag-checked loop so a stop() that races ahead of the loop actually starting still ends it.
            while !outcome.stopRequested.withLock({ $0 }) {
                CFRunLoopRunInMode(.defaultMode, 1.0, false)
            }

            CGEvent.tapEnable(tap: port, enable: false)
            CFRunLoopRemoveSource(loop, source, .commonModes)
            CFMachPortInvalidate(port)
            context.port = nil
            unmanaged.release()
            done.signal()
        }
        t.name = "freefall.interrupt-tap"
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()
        guard outcome.success else { throw ControlError.eventTapUnavailable }
        lock.withLock {
            thread = t
            finished = done
            stopBox = outcome
        }
    }

    public func stop() {
        lock.lock()
        let loop = runLoop
        let done = finished
        thread = nil
        runLoop = nil
        finished = nil
        let stopBox = stopBox
        self.stopBox = nil
        lock.unlock()
        guard let loop else { return }
        stopBox?.stopRequested.set(true)
        CFRunLoopStop(loop)
        done?.wait()
    }

    private final class OutcomeBox: @unchecked Sendable {
        var success = false
        let stopRequested = LockedBool()
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ v: Bool) { lock.withLock { value = v } }
    func withLock<T>(_ body: (Bool) -> T) -> T { lock.withLock { body(value) } }
}
