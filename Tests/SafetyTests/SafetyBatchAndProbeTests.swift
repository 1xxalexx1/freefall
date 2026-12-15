import XCTest
import FreefallCore
import Safety

final class SafetyBatchAndProbeTests: XCTestCase {
    // MARK: - Batch evaluation

    func testBatchReturnsPerStepVerdictsAndOverallMax() async {
        let engine = makeEngine()
        let counter = CallCount()
        let resolver: @Sendable (Int, ActionStep) async -> ElementDescriptor? = { index, step in
            counter.calls += 1
            return ElementDescriptor(id: "e\(index)", role: "AXButton", title: "Delete")
        }
        let steps: [ActionStep] = [
            .focusApp(bundleIDOrName: "Safari"),
            .clickElement(id: "e1"),
            .scroll(dx: 0, dy: 10),
            .typeText(text: "hello"),
        ]
        let batch = await engine.evaluate(batch: steps, resolver: resolver, app: TestApps.safari)

        XCTAssertEqual(batch.verdicts.count, 4)
        XCTAssertEqual(counter.calls, 1, "resolver must only run for click_element steps")
        assertSafe(batch.verdicts[0])
        assertConfirm(batch.verdicts[1], .high)
        assertSafe(batch.verdicts[2])
        assertSafe(batch.verdicts[3])
        XCTAssertEqual(batch.overall, batch.verdicts[1])
        XCTAssertEqual(batch.overall.stepIndex, 1)
    }

    func testBatchOverallPicksBlockedOverConfirm() async {
        let engine = makeEngine()
        let resolver: @Sendable (Int, ActionStep) async -> ElementDescriptor? = { index, _ in
            ElementDescriptor(id: "e\(index)", role: "AXSecureTextField", title: "Password")
        }
        let steps: [ActionStep] = [
            .clickElement(id: "e1"),
            .hotkey(keys: ["cmd", "q"]),
        ]
        let batch = await engine.evaluate(batch: steps, resolver: resolver, app: TestApps.safari)
        assertBlocked(batch.verdicts[0])
        assertConfirm(batch.verdicts[1], .medium)
        assertBlocked(batch.overall)
        XCTAssertEqual(batch.overall.stepIndex, 0)
    }

    func testBatchWithNilResolverTargetStillClassifies() async {
        let engine = makeEngine()
        let resolver: @Sendable (Int, ActionStep) async -> ElementDescriptor? = { _, _ in nil }
        let steps: [ActionStep] = [.clickElement(id: "missing"), .clickElement(id: "also-missing")]
        let batch = await engine.evaluate(batch: steps, resolver: resolver, app: TestApps.safari)
        XCTAssertEqual(batch.verdicts.count, 2)
        assertSafe(batch.verdicts[0])
        assertSafe(batch.verdicts[1])
        assertSafe(batch.overall)
    }

    func testEmptyBatchIsSafe() async {
        let engine = makeEngine()
        let batch = await engine.evaluate(batch: [], resolver: { _, _ in nil }, app: TestApps.safari)
        XCTAssertTrue(batch.verdicts.isEmpty)
        assertSafe(batch.overall)
    }

    func testBatchIndexesMatchStepPositions() async {
        let engine = makeEngine()
        let steps: [ActionStep] = [.wait(ms: 1), .wait(ms: 2), .hotkey(keys: ["cmd", "w"])]
        let batch = await engine.evaluate(batch: steps, resolver: { _, _ in nil }, app: TestApps.safari)
        XCTAssertEqual(batch.verdicts[0].stepIndex, 0)
        XCTAssertEqual(batch.verdicts[1].stepIndex, 1)
        XCTAssertEqual(batch.verdicts[2].stepIndex, 2)
        XCTAssertEqual(batch.overall.stepIndex, 2)
    }

    func testBatchFocusAppUpdatesEffectiveAppForSubsequentSteps() async {
        let engine = makeEngine()
        let steps: [ActionStep] = [
            .focusApp(bundleIDOrName: "Terminal"),
            .typeText(text: "echo hi", submit: true),
        ]
        let batch = await engine.evaluate(batch: steps, resolver: { _, _ in nil }, app: TestApps.safari)
        XCTAssertEqual(batch.verdicts.count, 2)
        assertSafe(batch.verdicts[0])
        assertConfirm(batch.verdicts[1], .high)
        assertConfirm(batch.overall, .high)
        XCTAssertEqual(batch.overall.stepIndex, 1)

        let hotkeyBatch = await engine.evaluate(
            batch: [.focusApp(bundleIDOrName: "Terminal"), .hotkey(keys: ["return"])],
            resolver: { _, _ in nil },
            app: TestApps.safari
        )
        assertSafe(hotkeyBatch.verdicts[0])
        assertConfirm(hotkeyBatch.verdicts[1], .high)
        assertConfirm(hotkeyBatch.overall, .high)
    }

    // MARK: - Probe

    private struct StubProbe: RiskProbeProvider, Sendable {
        enum Behavior: Sendable {
            case value(ProbeResult)
            case fail
            case hang
        }

        let behavior: Behavior

        func assess(summary: String) async throws -> ProbeResult {
            switch behavior {
            case .value(let result):
                return result
            case .fail:
                throw ProbeFailure()
            case .hang:
                try await Task.sleep(for: .seconds(100))
                throw ProbeFailure()
            }
        }
    }

    private struct ProbeFailure: Error, Sendable {}

    func testRiskyProbeEscalatesSafeToMedium() async {
        let engine = makeEngine()
        let verdict = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: nil, app: TestApps.safari,
            probe: StubProbe(behavior: .value(.risky("irreversible"))))
        assertConfirm(verdict, .medium)
        XCTAssertTrue(verdict.reasons.contains { $0.contains("irreversible") })
    }

    func testSafeProbeKeepsSafeVerdict() async {
        let engine = makeEngine()
        let verdict = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: nil, app: TestApps.safari,
            probe: StubProbe(behavior: .value(.safe())))
        assertSafe(verdict)
    }

    func testProbeNeverDowngradesConfirm() async {
        let engine = makeEngine()
        let target = ElementDescriptor(id: "e1", role: "AXButton", title: "Send")
        let cleared = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: target, app: TestApps.safari,
            probe: StubProbe(behavior: .value(.safe())))
        assertConfirm(cleared, .high)

        let flagged = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: target, app: TestApps.safari,
            probe: StubProbe(behavior: .value(.risky("probe says risky"))))
        assertConfirm(flagged, .high)
    }

    func testProbeNeverDowngradesBlocked() async {
        let engine = makeEngine()
        let cleared = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: nil, app: TestApps.onePassword,
            probe: StubProbe(behavior: .value(.safe())))
        assertBlocked(cleared)
    }

    func testProbeErrorsAreIgnoredFailSafe() async {
        let engine = makeEngine()
        let verdict = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: nil, app: TestApps.safari,
            probe: StubProbe(behavior: .fail))
        assertSafe(verdict)
    }

    func testProbeTimeoutKeepsRuleVerdict() async {
        let engine = SafetyPolicyEngine(redaction: RedactionPolicy(settings: .defaults), probeTimeout: 0.05)
        let verdict = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: nil, app: TestApps.safari,
            probe: StubProbe(behavior: .hang))
        assertSafe(verdict)
    }

    func testProbeReceivesTextSummaryOfStep() async {
        let engine = makeEngine()
        let probe = RecordingProbe()
        let target = ElementDescriptor(id: "e1", role: "AXButton", title: "Next")
        _ = await engine.evaluateWithProbe(
            step: .clickElement(id: "e1"), target: target, app: TestApps.safari, probe: probe)
        XCTAssertEqual(probe.summaries.count, 1)
        let summary = probe.summaries.first ?? ""
        XCTAssertTrue(summary.contains("click_element"))
        XCTAssertTrue(summary.contains("AXButton"))
        XCTAssertTrue(summary.contains("Safari"))
    }

    private final class RecordingProbe: RiskProbeProvider, @unchecked Sendable {
        private(set) var summaries: [String] = []

        func assess(summary: String) async throws -> ProbeResult {
            summaries.append(summary)
            return .safe()
        }
    }
}

private final class CallCount: @unchecked Sendable {
    var calls = 0
}
