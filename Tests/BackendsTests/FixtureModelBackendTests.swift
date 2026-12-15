import XCTest
@testable import Backends
import FreefallCore

final class FixtureModelBackendTests: XCTestCase {
    private let scenarioJSON = #"""
    {
      "id": "open-notes",
      "turns": [
        { "expect_contains": "open notes",
          "events": [
            {"text": "Opening Notes. "},
            {"tool_call": {"name": "desktop_act_batch", "arguments": {"steps": [{"action": "focus_app", "bundle_id_or_name": "Notes"}]}}},
            {"usage": {"input": 120, "output": 30, "cached_input": 100}}
          ],
          "stop_reason": "tool_use" },
        { "expect_contains": "opened",
          "events": [ {"delay_ms": 1}, {"text": "Done."}, {"tool_call": {"name": "desktop_done", "id": "fx-done", "arguments": {"summary": "ok"}}} ] },
        { "events": [ {"text": "bye"} ] }
      ]
    }
    """#

    private func make(clock: TickingClock = TickingClock(step: 7)) throws -> FixtureModelBackend {
        try FixtureModelBackend(json: Data(scenarioJSON.utf8), nowMs: { clock.now() })
    }

    func testJSONScenarioDecodes() throws {
        let s = try JSONDecoder().decode(FixtureScenario.self, from: Data(scenarioJSON.utf8))
        XCTAssertEqual(s.id, "open-notes")
        XCTAssertEqual(s.turns.count, 3)
        XCTAssertEqual(s.turns[0].expectContains, "open notes")
        XCTAssertEqual(s.turns[0].stopReason, .toolUse)
        XCTAssertEqual(s.turns[0].events[2], .usage(TokenUsage(input: 120, output: 30, cachedInput: 100)))
        XCTAssertEqual(s.turns[1].events[0], .delay(ms: 1))
        // Round-trips through its own encoder.
        let again = try JSONDecoder().decode(FixtureScenario.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(again, s)
    }

    func testReplaysTurnsInOrderWithEventsToolCallsUsageAndLatency() async throws {
        let backend = try make()
        XCTAssertEqual(backend.id, "fixture-open-notes")
        try await backend.startSession(config: sessionConfig(model: "fixture"))
        let sink = EventSink()
        let r1 = try await backend.sendTurn(TurnInput(text: "please open notes")) { await sink.add($0) }

        XCTAssertEqual(r1.stopReason, .toolUse)
        XCTAssertEqual(r1.usage, TokenUsage(input: 120, output: 30, cachedInput: 100))
        XCTAssertEqual(r1.latencyMs, 7)
        XCTAssertEqual(r1.toolCalls.count, 1)
        XCTAssertEqual(r1.toolCalls[0].id, "fx1_call1")
        XCTAssertEqual(r1.toolCalls[0].name, "desktop_act_batch")
        let call = try DesktopToolRegistry.decode(name: r1.toolCalls[0].name, argumentsJSON: r1.toolCalls[0].argumentsJSON)
        guard case .actBatch(let batch) = call else { return XCTFail("wrong tool") }
        XCTAssertEqual(batch.steps.count, 1)
        let events = await sink.events
        XCTAssertEqual(events.first, .textDelta("Opening Notes. "))
        XCTAssertEqual(events.last, .usage(TokenUsage(input: 120, output: 30, cachedInput: 100)))

        let r2 = try await backend.sendTurn(TurnInput(text: "", toolResults: [ToolResult(toolCallID: "fx1_call1", content: "opened Notes")])) { _ in }
        XCTAssertEqual(r2.stopReason, .toolUse, "default for a turn with a tool call")
        XCTAssertEqual(r2.toolCalls.map(\.id), ["fx-done"])

        let r3 = try await backend.sendTurn(TurnInput(text: "thanks")) { _ in }
        XCTAssertEqual(r3.stopReason, .endTurn)
        XCTAssertTrue(r3.toolCalls.isEmpty)
        let replayed = await backend.turnsReplayed
        XCTAssertEqual(replayed, 3)
    }

    func testExpectContainsMismatchAndExhaustionThrow() async throws {
        let backend = try make()
        try await backend.startSession(config: sessionConfig(model: "fixture"))
        do { _ = try await backend.sendTurn(TurnInput(text: "something else")) { _ in }; XCTFail() }
        catch let e as BackendError { guard case .fixture(let m) = e else { return XCTFail("\(e)") }; XCTAssertTrue(m.contains("open notes")) }

        // A mismatch must not consume the turn.
        _ = try await backend.sendTurn(TurnInput(text: "open notes")) { _ in }
        _ = try await backend.sendTurn(TurnInput(text: "", toolResults: [ToolResult(toolCallID: "x", content: "opened")])) { _ in }
        _ = try await backend.sendTurn(TurnInput(text: "z")) { _ in }
        do { _ = try await backend.sendTurn(TurnInput(text: "more")) { _ in }; XCTFail() }
        catch let e as BackendError { guard case .fixture = e else { return XCTFail("\(e)") } }
    }

    func testCancelMidDelayStopsPromptlyWithoutLaterEvents() async throws {
        let scenario = FixtureScenario(id: "slow", turns: [
            FixtureTurn(events: [.text("first"), .delay(ms: 10_000), .text("never")]),
            FixtureTurn(events: [.text("after")]),
        ])
        let backend = FixtureModelBackend(scenario: scenario)
        try await backend.startSession(config: sessionConfig(model: "fixture"))
        let sink = EventSink()
        let task = Task { try await backend.sendTurn(TurnInput(text: "go")) { await sink.add($0) } }
        let saw = await sink.waitFor { $0.contains(.textDelta("first")) }
        XCTAssertTrue(saw)
        try await Task.sleep(nanoseconds: 30_000_000)   // let it enter the delay
        let t0 = Date()
        await backend.cancelTurn()
        let r = try await task.value
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
        XCTAssertEqual(r.stopReason, .cancelled)
        let text = await sink.text
        XCTAssertEqual(text, "first")

        // The backend is reusable and the next fixture turn plays normally.
        let next = try await backend.sendTurn(TurnInput(text: "again")) { await sink.add($0) }
        XCTAssertEqual(next.stopReason, .endTurn)
        let all = await sink.text
        XCTAssertEqual(all, "firstafter")
    }

    func testCancellingTheCallerTaskAlsoStopsDelay() async throws {
        let backend = FixtureModelBackend(scenario: FixtureScenario(id: "s", turns: [
            FixtureTurn(events: [.delay(ms: 10_000), .text("never")])]))
        let task = Task { try await backend.sendTurn(TurnInput(text: "go")) { _ in } }
        try await Task.sleep(nanoseconds: 30_000_000)
        task.cancel()
        let r = try await task.value
        XCTAssertEqual(r.stopReason, .cancelled)
    }

    func testProgrammaticInitAndFileLoading() async throws {
        let scenario = FixtureScenario(id: "p", turns: [FixtureTurn(events: [.text("hi"), .usage(TokenUsage(input: 1, output: 2))])])
        let backend = FixtureModelBackend(scenario: scenario, id: "custom")
        XCTAssertEqual(backend.id, "custom")
        XCTAssertEqual(backend.capabilities.costTier, .local)
        let r = try await backend.sendTurn(TurnInput(text: "x")) { _ in }
        XCTAssertEqual(r.usage, TokenUsage(input: 1, output: 2))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("freefall-fixture-\(UUID().uuidString).json")
        try Data(scenarioJSON.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let fromFile = try FixtureModelBackend(contentsOf: url)
        XCTAssertEqual(fromFile.scenario.turns.count, 3)
        XCTAssertThrowsError(try FixtureModelBackend(contentsOf: url.appendingPathExtension("missing")))
        XCTAssertThrowsError(try FixtureModelBackend(json: Data("{\"id\":\"x\",\"turns\":[{\"events\":[{\"bogus\":1}]}]}".utf8)))
    }
}
