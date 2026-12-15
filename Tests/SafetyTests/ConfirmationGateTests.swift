import XCTest
import FreefallCore
import Safety

final class ConfirmationGateTests: XCTestCase {
    private let immediateSleeper: @Sendable (TimeInterval) async throws -> Void = { _ in }
    private let hangingSleeper: @Sendable (TimeInterval) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(3600))
    }

    private func request(summary: String, risk: ConfirmationRisk) -> ConfirmationRequest {
        ConfirmationRequest(summary: summary, risk: risk, details: "unit test")
    }

    private func waitUntilPending(_ gate: ConfirmationGate,
                                  _ condition: @Sendable (PendingConfirmation?) -> Bool) async -> PendingConfirmation? {
        for _ in 0..<1000 {
            let pending = await gate.currentPending
            if condition(pending) { return pending }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }

    // MARK: - Countdown semantics

    func testMediumRiskAutoApprovesAfterCountdown() async {
        let gate = ConfirmationGate(sleeper: immediateSleeper)
        let outcome = await gate.request(request(summary: "send email", risk: .medium), countdown: 3)
        XCTAssertEqual(outcome, .approved)
        let pending = await gate.currentPending
        XCTAssertNil(pending)
    }

    func testHighRiskTimeoutCountsAsDenial() async {
        let gate = ConfirmationGate(sleeper: immediateSleeper)
        let outcome = await gate.request(request(summary: "delete file", risk: .high), countdown: 3)
        XCTAssertEqual(outcome, .timedOut)
    }

    // MARK: - Explicit resolution

    func testExplicitApproveBeatsCountdown() async {
        let gate = ConfirmationGate(sleeper: hangingSleeper)
        let confirmation = request(summary: "pay", risk: .high)
        let task = Task { await gate.request(confirmation, countdown: 60) }
        let pending = await waitUntilPending(gate) { $0?.summary == "pay" }
        XCTAssertEqual(pending?.summary, "pay")
        XCTAssertEqual(pending?.risk, .high)
        XCTAssertEqual(pending?.countdown, 60)
        await gate.resolve(approved: true)
        let outcome = await task.value
        XCTAssertEqual(outcome, .approved)
    }

    func testExplicitDeny() async {
        let gate = ConfirmationGate(sleeper: hangingSleeper)
        let confirmation = request(summary: "pay", risk: .high)
        let task = Task { await gate.request(confirmation, countdown: 60) }
        _ = await waitUntilPending(gate) { $0?.summary == "pay" }
        await gate.resolve(approved: false)
        let outcome = await task.value
        XCTAssertEqual(outcome, .denied)
    }

    func testCancelAbortsPendingRequest() async {
        let gate = ConfirmationGate(sleeper: hangingSleeper)
        let confirmation = request(summary: "delete", risk: .high)
        let task = Task { await gate.request(confirmation, countdown: 60) }
        _ = await waitUntilPending(gate) { $0 != nil }
        await gate.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
    }

    func testNewRequestCancelsPreviousOne() async {
        let gate = ConfirmationGate(sleeper: hangingSleeper)
        let firstRequest = request(summary: "first", risk: .medium)
        let first = Task { await gate.request(firstRequest, countdown: 60) }
        _ = await waitUntilPending(gate) { $0?.summary == "first" }
        let secondRequest = request(summary: "second", risk: .medium)
        let second = Task { await gate.request(secondRequest, countdown: 60) }
        let pending = await waitUntilPending(gate) { $0?.summary == "second" }
        XCTAssertEqual(pending?.summary, "second")
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome, .cancelled)
        await gate.resolve(approved: true)
        let secondOutcome = await second.value
        XCTAssertEqual(secondOutcome, .approved)
    }

    func testResolveWithoutPendingRequestIsNoop() async {
        let gate = ConfirmationGate(sleeper: immediateSleeper)
        await gate.resolve(approved: true)
        await gate.cancel()
        let pending = await gate.currentPending
        XCTAssertNil(pending)
    }

    // MARK: - HUD stream

    func testPendingStatesStreamPublishesAndClears() async {
        let gate = ConfirmationGate(sleeper: hangingSleeper)
        let stream = await gate.pendingStates()
        var iterator = stream.makeAsyncIterator()
        let snapshot = (await iterator.next()) ?? nil
        XCTAssertNil(snapshot, "subscription snapshot has no pending confirmation")

        let confirmation = request(summary: "send", risk: .medium)
        let task = Task { await gate.request(confirmation) }
        let pending = (await iterator.next()) ?? nil
        XCTAssertEqual(pending?.summary, "send")
        XCTAssertEqual(pending?.risk, .medium)
        XCTAssertEqual(pending?.countdown, 3)

        await gate.resolve(approved: false)
        let outcome = await task.value
        XCTAssertEqual(outcome, .denied)
        let cleared = (await iterator.next()) ?? nil
        XCTAssertNil(cleared, "pending state must clear after resolution")
    }

    func testDefaultCountdownIsThreeSeconds() async {
        let gate = ConfirmationGate(sleeper: hangingSleeper)
        let confirmation = request(summary: "send", risk: .high)
        let task = Task { await gate.request(confirmation) }
        let pending = await waitUntilPending(gate) { $0 != nil }
        XCTAssertEqual(pending?.countdown, 3)
        await gate.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
    }
}
