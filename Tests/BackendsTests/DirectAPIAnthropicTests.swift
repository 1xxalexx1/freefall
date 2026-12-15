import XCTest
@testable import Backends
import FreefallCore

final class DirectAPIAnthropicTests: XCTestCase {
    private let model = "claude-sonnet-4-5"

    func testStreamReplayAssemblesFragmentedToolCallUsageAndCost() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicToolTurn))])
        let backend = makeBackend(.anthropic, model: model, transport: transport, clock: TickingClock(step: 250))
        try await backend.startSession(config: sessionConfig(model: model))
        let sink = EventSink()
        let result = try await send(backend, TurnInput(text: "open notes"), sink: sink)

        XCTAssertEqual(result.stopReason, .toolUse)
        XCTAssertEqual(result.toolCalls.count, 1)
        XCTAssertEqual(result.toolCalls[0].id, "toolu_01A")
        XCTAssertEqual(result.toolCalls[0].name, "desktop_act_batch")
        XCTAssertEqual(result.toolCalls[0].argumentsJSON, #"{"steps": [{"action": "click_element", "id": "e12"}]}"#)
        XCTAssertEqual(result.usage, TokenUsage(input: 1000, output: 500, cachedInput: 2000))
        XCTAssertEqual(result.latencyMs, 250)

        let events = await sink.events
        XCTAssertEqual(events, [
            .textDelta("Opening "), .textDelta("Notes."),
            .toolCall(id: "toolu_01A", name: "desktop_act_batch", argumentsJSON: #"{"steps": [{"action": "click_element", "id": "e12"}]}"#),
            .usage(TokenUsage(input: 1000, output: 500, cachedInput: 2000)),
        ])
        // The assembled arguments decode through the real tool registry.
        XCTAssertNoThrow(try DesktopToolRegistry.decode(name: result.toolCalls[0].name, argumentsJSON: result.toolCalls[0].argumentsJSON))

        // (1000*3 + 500*15 + 2000*0.30) / 1e6
        let cost = await backend.lastTurnCostUSD
        XCTAssertEqual(cost, 0.0111, accuracy: 1e-9)
        let total = await backend.sessionCostUSD
        XCTAssertEqual(total, 0.0111, accuracy: 1e-9)
    }

    func testRequestShapeHeadersImageToolsAndKeyNotInURL() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicEndTurn))])
        let backend = makeBackend(.anthropic, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        _ = try await send(backend, TurnInput(text: "what is on screen?", imageData: jpeg))

        let req = await transport.requests[0]
        XCTAssertEqual(req.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-api-key"), TestKeys.anthropic)
        XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertEqual(req.value(forHTTPHeaderField: "content-type"), "application/json")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(req.url!.absoluteString.contains(TestKeys.anthropic))
        XCTAssertNil(req.url?.query)

        let body = jsonBody(req)
        XCTAssertEqual(body["model"]?.stringValue, model)
        XCTAssertEqual(body["stream"]?.boolValue, true)
        XCTAssertNotNil(body["max_tokens"]?.doubleValue)
        XCTAssertEqual(body["system"]?.arrayValue?.first?["text"]?.stringValue, "You are Freefall.")

        let tools = try XCTUnwrap(body["tools"]?.arrayValue)
        XCTAssertEqual(tools.count, DesktopToolRegistry.tools.count)
        let act = try XCTUnwrap(tools.first { $0["name"]?.stringValue == "desktop_act_batch" })
        XCTAssertEqual(act["input_schema"]?["type"]?.stringValue, "object")
        XCTAssertNotNil(act["description"]?.stringValue)
        XCTAssertNil(act["parameters"])

        let content = try XCTUnwrap(body["messages"]?.arrayValue?.first?["content"]?.arrayValue)
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"]?.stringValue, "image")
        XCTAssertEqual(content[0]["source"]?["type"]?.stringValue, "base64")
        XCTAssertEqual(content[0]["source"]?["media_type"]?.stringValue, "image/jpeg")
        XCTAssertEqual(content[0]["source"]?["data"]?.stringValue, jpeg.base64EncodedString())
        XCTAssertEqual(content[1]["type"]?.stringValue, "text")
        XCTAssertEqual(content[1]["text"]?.stringValue, "what is on screen?")
    }

    func testToolResultPairingAndImagesDroppedFromOlderTurns() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicToolTurn)), .lines(lines(Samples.anthropicEndTurn))])
        let backend = makeBackend(.anthropic, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        let first = try await send(backend, TurnInput(text: "open notes", imageData: jpeg))
        let second = try await send(backend, TurnInput(
            text: "", imageData: jpeg, imageMimeType: "image/png",
            toolResults: [ToolResult(toolCallID: first.toolCalls[0].id, content: "clicked e12", isError: false)]))
        XCTAssertEqual(second.stopReason, .endTurn)

        let requests = await transport.requests
        let msgs = try XCTUnwrap(jsonBody(requests[1])["messages"]?.arrayValue)
        XCTAssertEqual(msgs.map { $0["role"]?.stringValue }, ["user", "assistant", "user"])

        // Turn 1: text kept, image dropped.
        let u1 = try XCTUnwrap(msgs[0]["content"]?.arrayValue)
        XCTAssertEqual(u1.map { $0["type"]?.stringValue }, ["text"])

        // Assistant echoes text + tool_use with parsed input object.
        let a = try XCTUnwrap(msgs[1]["content"]?.arrayValue)
        XCTAssertEqual(a.map { $0["type"]?.stringValue }, ["text", "tool_use"])
        XCTAssertEqual(a[1]["id"]?.stringValue, "toolu_01A")
        XCTAssertEqual(a[1]["input"]?["steps"]?.arrayValue?.first?["id"]?.stringValue, "e12")

        // Turn 2: tool_result first (paired by id), then the new image; no empty text block.
        let u2 = try XCTUnwrap(msgs[2]["content"]?.arrayValue)
        XCTAssertEqual(u2.map { $0["type"]?.stringValue }, ["tool_result", "image"])
        XCTAssertEqual(u2[0]["tool_use_id"]?.stringValue, "toolu_01A")
        XCTAssertEqual(u2[0]["content"]?.stringValue, "clicked e12")
        XCTAssertNil(u2[0]["is_error"])
        XCTAssertEqual(u2[1]["source"]?["media_type"]?.stringValue, "image/png")
    }

    func testUnknownToolResultIdThrowsAndMissingResultIsSynthesizedAsError() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicToolTurn)), .lines(lines(Samples.anthropicEndTurn))])
        let backend = makeBackend(.anthropic, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        _ = try await send(backend, TurnInput(text: "go"))

        do {
            _ = try await send(backend, TurnInput(text: "", toolResults: [ToolResult(toolCallID: "nope", content: "x")]))
            XCTFail("expected invalidRequest")
        } catch let e as BackendError {
            guard case .invalidRequest = e else { return XCTFail("wrong error \(e)") }
        }
        let sent = await transport.requests.count
        XCTAssertEqual(sent, 1, "invalid turn must not hit the network")

        // Omitting the result keeps the conversation valid with a synthetic error result.
        _ = try await send(backend, TurnInput(text: "continue"))
        let req = await transport.requests[1]
        let u = try XCTUnwrap(jsonBody(req)["messages"]?.arrayValue?.last?["content"]?.arrayValue)
        XCTAssertEqual(u[0]["type"]?.stringValue, "tool_result")
        XCTAssertEqual(u[0]["is_error"]?.boolValue, true)
    }

    func testToolErrorResultFlagged() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicToolTurn)), .lines(lines(Samples.anthropicEndTurn))])
        let backend = makeBackend(.anthropic, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        let first = try await send(backend, TurnInput(text: "go"))
        _ = try await send(backend, TurnInput(text: "", toolResults: [
            ToolResult(toolCallID: first.toolCalls[0].id, content: "assertion failed", isError: true)]))
        let req = await transport.requests[1]
        let u = try XCTUnwrap(jsonBody(req)["messages"]?.arrayValue?.last?["content"]?.arrayValue)
        XCTAssertEqual(u[0]["is_error"]?.boolValue, true)
    }

    func testInStreamErrorEventThrowsAndRollsBackHistory() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicOverloaded)), .lines(lines(Samples.anthropicEndTurn))])
        let backend = makeBackend(.anthropic, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        do {
            _ = try await send(backend, TurnInput(text: "first try"))
            XCTFail("expected error")
        } catch let e as BackendError {
            XCTAssertEqual(e, .stream("overloaded_error: Overloaded"))
        }
        _ = try await send(backend, TurnInput(text: "second try"))
        let second = await transport.requests[1]
        let msgs = try XCTUnwrap(jsonBody(second)["messages"]?.arrayValue)
        XCTAssertEqual(msgs.count, 1, "failed turn must not linger in history")
        XCTAssertEqual(msgs[0]["content"]?.arrayValue?.first?["text"]?.stringValue, "second try")
    }

    func testTruncatedStreamIsAnError() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicTextThenHang))])   // finite, no message_stop
        let backend = makeBackend(.anthropic, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        do {
            _ = try await send(backend, TurnInput(text: "hi"))
            XCTFail("expected error")
        } catch let e as BackendError {
            guard case .stream = e else { return XCTFail("wrong error \(e)") }
        }
    }

    func testMissingKeyFailsAtStartSession() async {
        let backend = makeBackend(.anthropic, model: model, transport: FakeTransport([]), env: [:])
        do {
            try await backend.startSession(config: sessionConfig(model: model))
            XCTFail("expected missingAPIKey")
        } catch let e as BackendError {
            XCTAssertEqual(e, .missingAPIKey(provider: "Anthropic"))
        } catch { XCTFail("\(error)") }
    }

    func testSendTurnWithoutSessionThrows() async {
        let backend = makeBackend(.anthropic, model: model, transport: FakeTransport([]))
        do { _ = try await send(backend, TurnInput(text: "x")); XCTFail() }
        catch let e as BackendError { XCTAssertEqual(e, .noSession) }
        catch { XCTFail("\(error)") }
    }
}
