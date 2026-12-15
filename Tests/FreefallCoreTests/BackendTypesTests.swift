import XCTest
@testable import FreefallCore

final class BackendTypesTests: XCTestCase {
    struct Fake: ModelBackend {
        let id = "fake"
        let capabilities = BackendCapabilities(supportsImages: true, supportsToolCalls: true, supportsStreaming: true, costTier: .local, latencyNote: "fast")
        func startSession(config: SessionConfig) async throws {}
        func sendTurn(_ turn: TurnInput, onEvent: @Sendable (AgentEvent) async -> Void) async throws -> TurnResult {
            await onEvent(.textDelta("hi"))
            await onEvent(.toolCall(id: "1", name: DesktopToolName.done, argumentsJSON: "{}"))
            return TurnResult(stopReason: .toolUse, usage: TokenUsage(input: 1, output: 2), latencyMs: 3,
                              toolCalls: [ToolCall(id: "1", name: DesktopToolName.done, argumentsJSON: "{}")])
        }
        func cancelTurn() async {}
        func closeSession() async {}
    }

    func testProtocolConformanceAndCodables() async throws {
        let b: any ModelBackend = Fake()
        try await b.startSession(config: SessionConfig(systemPrompt: "p", model: "m", effort: "low", mode: .guide,
                                                       tools: DesktopToolRegistry.tools.map(\.asToolDefinition)))
        let events = EventBox()
        let r = try await b.sendTurn(TurnInput(text: "go", imageData: Data([0xFF, 0xD8]))) { await events.add($0) }
        let got = await events.all
        XCTAssertEqual(got.count, 2)
        XCTAssertEqual(r.stopReason, .toolUse)
        XCTAssertEqual(r.usage + TokenUsage(cachedInput: 4), TokenUsage(input: 1, output: 2, cachedInput: 4))
        XCTAssertEqual(TurnInput(text: "x", imageData: Data([1])).imageMimeType, "image/jpeg")
        XCTAssertNil(TurnInput(text: "x").imageMimeType)

        let cfg = SessionConfig(systemPrompt: "p", model: "m", tools: DesktopToolRegistry.tools.map(\.asToolDefinition))
        XCTAssertEqual(try JSONDecoder().decode(SessionConfig.self, from: JSONEncoder().encode(cfg)), cfg)
    }

    actor EventBox { var all: [AgentEvent] = []; func add(_ e: AgentEvent) { all.append(e) } }
}
