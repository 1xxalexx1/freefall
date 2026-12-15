import Foundation
import FreefallCore

/// A pending confirmation as published to the HUD.
public struct PendingConfirmation: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let summary: String
    public let details: String
    public let risk: ConfirmationRisk
    public let countdown: TimeInterval

    public init(id: UUID = UUID(), summary: String, details: String, risk: ConfirmationRisk, countdown: TimeInterval) {
        self.id = id
        self.summary = summary
        self.details = details
        self.risk = risk
        self.countdown = countdown
    }
}

/// Terminal outcome of a confirmation request.
public enum ConfirmationOutcome: Sendable, Equatable {
    /// Approved, either explicitly (`resolve(approved: true)`) or, for medium risk,
    /// automatically once the countdown elapsed without a veto.
    case approved
    /// Explicitly denied by the user (`resolve(approved: false)`).
    case denied
    /// The countdown expired on a **high**-risk request. Treat as a denial:
    /// high-risk actions require explicit approval, silence does not consent.
    case timedOut
    /// Aborted by the hijack/kill switch, or superseded by a newer request.
    case cancelled
}

/// Mediates risky actions between the safety engine and the user (HUD click, voice).
///
/// Semantics (SPEC section 8: "3-second countdown or explicit confirm"):
/// - **medium risk**: the countdown is a veto window. If it expires with no explicit
///   response, the request is **auto-approved** (returns `.approved`) so routine
///   medium-risk steps are not stalled waiting for a click.
/// - **high risk**: the countdown never approves. If it expires without an explicit
///   `resolve(approved: true)`, the request returns `.timedOut`, which callers must
///   treat as a denial.
public actor ConfirmationGate {
    /// Injectable sleep used for the countdown; defaults to `Task.sleep`.
    public static let defaultSleeper: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }

    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    private struct Awaiting {
        let id: UUID
        let pending: PendingConfirmation
        let continuation: CheckedContinuation<ConfirmationOutcome, Never>
        let expiryTask: Task<Void, Never>
    }

    private var awaiting: Awaiting?
    private var subscribers: [UUID: AsyncStream<PendingConfirmation?>.Continuation] = [:]

    public init(sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = ConfirmationGate.defaultSleeper) {
        self.sleeper = sleeper
    }

    /// The currently pending confirmation, if any.
    public var currentPending: PendingConfirmation? {
        awaiting?.pending
    }

    /// Suspends until the request is resolved. Only one request is pending at a
    /// time; a new request cancels the previous one (which returns `.cancelled`).
    public func request(_ request: ConfirmationRequest, countdown: TimeInterval = 3) async -> ConfirmationOutcome {
        if let previous = awaiting {
            awaiting = nil
            previous.expiryTask.cancel()
            previous.continuation.resume(returning: .cancelled)
        }
        let pending = PendingConfirmation(summary: request.summary, details: request.details,
                                          risk: request.risk, countdown: countdown)
        let id = pending.id
        let expiryTask = Task { [sleeper] in
            do {
                try await sleeper(countdown)
            } catch {
                return
            }
            self.handleExpiry(id: id)
        }
        publish(pending)
        return await withCheckedContinuation { continuation in
            awaiting = Awaiting(id: id, pending: pending, continuation: continuation, expiryTask: expiryTask)
        }
    }

    /// Explicit user decision, from a HUD click or a voice approval/denial.
    public func resolve(approved: Bool) {
        finish(approved ? .approved : .denied)
    }

    /// Hijack / kill switch: abort the pending confirmation.
    public func cancel() {
        finish(.cancelled)
    }

    /// Stream of pending state for the HUD: yields the current value on subscription,
    /// then every change. `nil` means no confirmation is showing.
    public func pendingStates() -> AsyncStream<PendingConfirmation?> {
        let subscriberID = UUID()
        return AsyncStream { continuation in
            subscribers[subscriberID] = continuation
            continuation.yield(awaiting?.pending)
            continuation.onTermination = { _ in
                Task { await self.removeSubscriber(subscriberID) }
            }
        }
    }

    private func finish(_ outcome: ConfirmationOutcome) {
        guard let current = awaiting else { return }
        awaiting = nil
        current.expiryTask.cancel()
        publish(nil)
        current.continuation.resume(returning: outcome)
    }

    private func handleExpiry(id: UUID) {
        guard let current = awaiting, current.id == id else { return }
        awaiting = nil
        publish(nil)
        switch current.pending.risk {
        case .medium:
            current.continuation.resume(returning: .approved)
        case .high:
            current.continuation.resume(returning: .timedOut)
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func publish(_ pending: PendingConfirmation?) {
        for continuation in subscribers.values {
            continuation.yield(pending)
        }
    }
}
