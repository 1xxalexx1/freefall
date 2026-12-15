import Foundation

/// Result of an external (fast LLM) risk probe.
public struct ProbeResult: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case safe
        case risky(reason: String)
    }

    public let outcome: Outcome

    public init(outcome: Outcome) {
        self.outcome = outcome
    }

    public static func safe() -> ProbeResult {
        ProbeResult(outcome: .safe)
    }

    public static func risky(_ reason: String) -> ProbeResult {
        ProbeResult(outcome: .risky(reason: reason))
    }
}

/// External risk assessor consulted for a second opinion on steps the deterministic
/// rules call safe. Probe errors and timeouts are treated as "no answer": the
/// deterministic rule verdict stands (fail-safe).
public protocol RiskProbeProvider: Sendable {
    func assess(summary: String) async throws -> ProbeResult
}
