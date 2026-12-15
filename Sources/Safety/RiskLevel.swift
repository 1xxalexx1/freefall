import Foundation
import FreefallCore

/// Tiered outcome of the deterministic safety classifier.
public enum RiskLevel: Sendable, Equatable {
    /// Auto-run: no user interaction required.
    case safe
    /// Requires the confirmation gate (countdown and/or explicit approval) before execution.
    case confirm(risk: ConfirmationRisk)
    /// Never executes; the reason explains why.
    case blocked(reason: String)

    /// Ordering used to pick the worst verdict of a batch:
    /// safe < confirm(medium) < confirm(high) < blocked.
    public var severity: Int {
        switch self {
        case .safe: return 0
        case .confirm(let risk): return risk == .high ? 2 : 1
        case .blocked: return 3
        }
    }
}

/// Result of evaluating one action step.
public struct SafetyVerdict: Sendable, Equatable {
    public let level: RiskLevel
    public let reasons: [String]
    public let stepIndex: Int

    public init(level: RiskLevel, reasons: [String], stepIndex: Int) {
        self.level = level
        self.reasons = reasons
        self.stepIndex = stepIndex
    }
}
