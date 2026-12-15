import Foundation

/// Cancellation handle for a scheduled overlay expiry.
public struct OverlayCancellable: Sendable {
    private let cancelAction: @Sendable () -> Void

    public init(cancelAction: @escaping @Sendable () -> Void) {
        self.cancelAction = cancelAction
    }

    public func cancel() {
        cancelAction()
    }
}

/// Injectable clock + scheduler so overlay TTL expiry is deterministic in tests.
public protocol OverlayScheduler: Sendable {
    func now() -> TimeInterval

    /// Schedules `action` to run after `delay` seconds according to this
    /// scheduler's clock. The action always runs on the main actor.
    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor @Sendable () -> Void
    ) -> OverlayCancellable
}

/// Production scheduler: wall clock plus main-actor task sleeps.
public struct DefaultOverlayScheduler: OverlayScheduler {
    public init() {}

    public func now() -> TimeInterval {
        Date().timeIntervalSinceReferenceDate
    }

    public func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor @Sendable () -> Void
    ) -> OverlayCancellable {
        let task = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(max(delay, 0)))
            } catch {
                return
            }
            action()
        }
        return OverlayCancellable(cancelAction: { task.cancel() })
    }
}
