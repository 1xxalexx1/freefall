import Foundation
import FreefallCore

private enum ProbeRace: Sendable {
    case probe(ProbeResult?)
    case timedOut
}

/// Verdicts for every step of an act_batch plus the worst (max-severity) verdict.
public struct BatchSafetyVerdict: Sendable, Equatable {
    public let verdicts: [SafetyVerdict]
    /// The highest-severity verdict in the batch (first one wins on ties).
    public let overall: SafetyVerdict

    public init(verdicts: [SafetyVerdict], overall: SafetyVerdict) {
        self.verdicts = verdicts
        self.overall = overall
    }
}

/// Deterministic, data-driven safety classifier for action steps.
///
/// Tiers (SPEC section 8):
/// - **safe**: focus_app, scroll, wait, navigation clicks, read-only hotkeys, annotations.
/// - **confirm(risk:)**: destructive/external click targets, destructive hotkeys,
///   typing or submitting into terminals, messaging send hotkeys, financial windows,
///   and medium-risk hotkeys (quit/close).
/// - **blocked(reason:)**: privacy-blocklist and authentication prompt apps,
///   secure text fields, sudo, sensitive System Settings panes, focus_app to blocked apps.
public struct SafetyPolicyEngine: Sendable {
    public let rules: SafetyRules
    public let redaction: RedactionPolicy
    /// Maximum wall time a probe may take before its answer is discarded (default 800ms).
    public let probeTimeout: TimeInterval
    /// Injectable sleep used to enforce `probeTimeout`; defaults to `Task.sleep`.
    public let probeSleeper: @Sendable (TimeInterval) async throws -> Void

    public static let defaultProbeSleeper: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }

    public init(rules: SafetyRules = SafetyRules(),
                redaction: RedactionPolicy,
                probeTimeout: TimeInterval = 0.8,
                probeSleeper: @escaping @Sendable (TimeInterval) async throws -> Void = SafetyPolicyEngine.defaultProbeSleeper) {
        self.rules = rules
        self.redaction = redaction
        self.probeTimeout = probeTimeout
        self.probeSleeper = probeSleeper
    }

    public init(settings: FreefallSettings, rules: SafetyRules = SafetyRules(),
                probeTimeout: TimeInterval = 0.8,
                probeSleeper: @escaping @Sendable (TimeInterval) async throws -> Void = SafetyPolicyEngine.defaultProbeSleeper) {
        self.init(rules: rules, redaction: RedactionPolicy(settings: settings),
                  probeTimeout: probeTimeout, probeSleeper: probeSleeper)
    }

    // MARK: - Single step

    /// Classifies one step. `target` is the resolved element for click steps
    /// (nil is allowed for `click_xy` and unresolved ids).
    public func evaluate(step: ActionStep, target: ElementDescriptor?, app: AppContext) -> SafetyVerdict {
        verdict(step: step, target: target, app: app, stepIndex: 0)
    }

    // MARK: - Batch

    /// Classifies every step of a batch. The resolver is consulted only for
    /// `click_element` steps (index and step passed through); it may return nil.
    /// `overall` is the highest-severity verdict.
    public func evaluate(batch: [ActionStep],
                         resolver: @Sendable (_ index: Int, _ step: ActionStep) async -> ElementDescriptor?,
                         app: AppContext) async -> BatchSafetyVerdict {
        var verdicts: [SafetyVerdict] = []
        verdicts.reserveCapacity(batch.count)
        var effectiveApp = app
        for (index, step) in batch.enumerated() {
            let target: ElementDescriptor?
            if case .clickElement = step {
                target = await resolver(index, step)
            } else {
                target = nil
            }
            verdicts.append(verdict(step: step, target: target, app: effectiveApp, stepIndex: index))
            if case .focusApp(let focusTarget, _) = step {
                effectiveApp = AppContext(bundleID: focusTarget, appName: focusTarget, windowTitle: "")
            }
        }
        var overall = SafetyVerdict(level: .safe, reasons: [], stepIndex: 0)
        for candidate in verdicts where candidate.level.severity > overall.level.severity {
            overall = candidate
        }
        return BatchSafetyVerdict(verdicts: verdicts, overall: overall)
    }

    // MARK: - Probe

    /// Rule verdict plus an optional external probe. The probe may escalate a
    /// safe verdict to confirm(medium); it never downgrades confirm/blocked, and
    /// probe errors or timeouts (after `probeTimeout`) leave the rule verdict untouched.
    public func evaluateWithProbe(step: ActionStep, target: ElementDescriptor?, app: AppContext,
                                  probe: RiskProbeProvider) async -> SafetyVerdict {
        let ruleVerdict = verdict(step: step, target: target, app: app, stepIndex: 0)
        guard case .safe = ruleVerdict.level else { return ruleVerdict }

        let summary = probeSummary(step: step, target: target, app: app)
        let raced = await withTaskGroup(of: ProbeRace.self) { group in
            group.addTask { .probe(try? await probe.assess(summary: summary)) }
            group.addTask {
                try? await self.probeSleeper(self.probeTimeout)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        if case .probe(.some(let result)) = raced, case .risky(let reason) = result.outcome {
            return SafetyVerdict(level: .confirm(risk: .medium),
                                 reasons: ruleVerdict.reasons + ["probe flagged risk: \(reason)"],
                                 stepIndex: ruleVerdict.stepIndex)
        }
        return ruleVerdict
    }

    /// Text summary of a step handed to probes (text only; never raw pixels or values).
    public func probeSummary(step: ActionStep, target: ElementDescriptor?, app: AppContext) -> String {
        var parts = ["action: \(step.actionName)"]
        if let target {
            parts.append("target: \(target.role) '\(target.title ?? "")'")
        }
        parts.append("app: \(app.displayName)")
        if let title = app.windowTitle {
            parts.append("window: \(title)")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Classification

    private struct Finding: Sendable {
        let risk: ConfirmationRisk
        let reason: String
    }

    private func verdict(step: ActionStep, target: ElementDescriptor?, app: AppContext, stepIndex: Int) -> SafetyVerdict {
        let blocked = blockedReasons(step: step, target: target, app: app)
        if !blocked.isEmpty {
            return SafetyVerdict(level: .blocked(reason: blocked[0]), reasons: blocked, stepIndex: stepIndex)
        }
        let findings = confirmFindings(step: step, target: target, app: app)
        if !findings.isEmpty {
            let risk: ConfirmationRisk = findings.contains { $0.risk == .high } ? .high : .medium
            return SafetyVerdict(level: .confirm(risk: risk), reasons: findings.map(\.reason), stepIndex: stepIndex)
        }
        return SafetyVerdict(level: .safe, reasons: [], stepIndex: stepIndex)
    }

    private func blockedReasons(step: ActionStep, target: ElementDescriptor?, app: AppContext) -> [String] {
        var reasons: [String] = []
        if rules.isAuthenticationPrompt(app: app) {
            reasons.append("frontmost app '\(app.displayName)' is an authentication/Keychain prompt")
        }
        if redaction.isBlocked(app: app) {
            reasons.append("frontmost app '\(app.displayName)' is on the privacy blocklist")
        }
        switch step {
        case .typeText(let text, _, _):
            if SafetyRules.matchesKeyword(rules.sudoKeyword, in: text) {
                reasons.append("type_text contains '\(rules.sudoKeyword)'")
            }
            if app.focusedElementIsSecure || redaction.shouldRedactNode(role: app.focusedElementRole, subrole: nil) {
                reasons.append("typing into a secure text field")
            }
        case .clickElement, .clickXY, .drag:
            if redaction.shouldRedactNode(role: target?.role, subrole: target?.subrole)
                || (target == nil && app.focusedElementIsSecure) {
                reasons.append("interacting with a secure text field")
            }
        case .focusApp(let bundleIDOrName, _):
            let candidate = AppContext(bundleID: bundleIDOrName, appName: bundleIDOrName)
            if rules.isAuthenticationPrompt(app: candidate) || redaction.isBlocked(app: candidate) {
                reasons.append("focus_app targets blocked app '\(bundleIDOrName)'")
            }
        case .hotkey, .scroll, .wait:
            break
        }
        if isInteracting(step) && rules.isSystemSettings(app: app) && rules.hasSensitiveSettingsTitle(app: app) {
            reasons.append("interacting with System Settings pane '\(app.windowTitle ?? "")'")
        }
        return reasons
    }

    private func confirmFindings(step: ActionStep, target: ElementDescriptor?, app: AppContext) -> [Finding] {
        var findings: [Finding] = []
        switch step {
        case .clickElement, .clickXY:
            if let title = target?.title,
               let keyword = rules.destructiveKeywords.first(where: { SafetyRules.matchesKeyword($0, in: title) }) {
                findings.append(Finding(risk: .high,
                                        reason: "target '\(title)' matches destructive/external keyword '\(keyword)'"))
            }
        case .hotkey(let keys, _):
            let hotkey = SafetyRules.canonicalHotkey(keys)
            if rules.destructiveHotkeys.contains(hotkey) {
                findings.append(Finding(risk: .high, reason: "hotkey \(hotkey) is destructive"))
            }
            if rules.mediumHotkeys.contains(hotkey) {
                findings.append(Finding(risk: .medium, reason: "hotkey \(hotkey) can close or quit the app"))
            }
            if rules.sendHotkeys.contains(hotkey) && rules.isMessaging(app: app) {
                findings.append(Finding(risk: .high, reason: "hotkey \(hotkey) sends a message in \(app.displayName)"))
            }
            if rules.terminalSubmitHotkeys.contains(hotkey) && rules.isTerminal(app: app) {
                findings.append(Finding(risk: .high, reason: "hotkey \(hotkey) submits a command in \(app.displayName)"))
            }
        case .typeText:
            if rules.isTerminal(app: app) {
                findings.append(Finding(risk: .high, reason: "typing into terminal app \(app.displayName)"))
            }
        case .drag, .focusApp, .scroll, .wait:
            break
        }
        if isInteracting(step) && rules.matchesTitle(app.windowTitle, rules.financialTitleKeywords) {
            findings.append(Finding(risk: .high, reason: "financial context window '\(app.windowTitle ?? "")'"))
        }
        return findings
    }

    private func isInteracting(_ step: ActionStep) -> Bool {
        switch step {
        case .clickElement, .clickXY, .drag, .typeText:
            return true
        case .hotkey, .scroll, .focusApp, .wait:
            return false
        }
    }
}
