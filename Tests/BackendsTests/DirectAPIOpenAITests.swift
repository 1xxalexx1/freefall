import XCTest
@testable import Backends
import FreefallCore

final class DirectAPIOpenAITests: XCTestCase {
    private let openAI = DirectAPIBackend.Provider.openAICompatible(baseURL: URL(string: "https://api.openai.com/v1")!)
    private let ollama = DirectAPIBackend.Provider.openAICompatible(baseURL: URL(string: "http://localhost:11434/v1")!)

    func testStreamReplayAssemblesParallelFragmentedToolCallsAndCachedUsage() async throws {
        let transport = FakeTransport([.lines(lines(Samples.openAIToolTurn))])
        let backend = makeBackend(openAI, model: "gpt-4o", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
        let sink = EventSink()
        let result = try await send(backend, TurnInput(text: "go"), sink: sink)

        XCTAssertEqual(result.stopReason, .toolUse)
        XCTAssertEqual(result.toolCalls.map(\.id), ["call_abc", "call_def"])
        XCTAssertEqual(result.toolCalls[0].name, "desktop_act_batch")
        XCTAssertEqual(result.toolCalls[0].argumentsJSON, #"{"steps": [{"action":"wait","ms":100}]}"#)
        XCTAssertEqual(result.toolCalls[1].name, "desktop_done")
        XCTAssertEqual(result.toolCalls[1].argumentsJSON, #"{"summary":"ok"}"#)
        // prompt_tokens includes the cached ones; TokenUsage keeps them separate.
        XCTAssertEqual(result.usage, TokenUsage(input: 500, output: 80, cachedInput: 1000))
        let text = await sink.text
        XCTAssertEqual(text, "Clicking now.")

        // gpt-4o: (500*2.5 + 80*10 + 1000*1.25) / 1e6
        let cost = await backend.lastTurnCostUSD
        XCTAssertEqual(cost, 0.0033, accuracy: 1e-9)
    }

    func testRequestShapeBearerImageDataURIToolsAndUsageOption() async throws {
        let transport = FakeTransport([.lines(lines(Samples.openAIStop))])
        let backend = makeBackend(openAI, model: "gpt-4o", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
        _ = try await send(backend, TurnInput(text: "look", imageData: jpeg))

        let req = await transport.requests[0]
        XCTAssertEqual(req.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(TestKeys.openai)")
        XCTAssertNil(req.value(forHTTPHeaderField: "x-api-key"))
        XCTAssertFalse(req.url!.absoluteString.contains(TestKeys.openai))

        let body = jsonBody(req)
        XCTAssertEqual(body["stream"]?.boolValue, true)
        XCTAssertEqual(body["stream_options"]?["include_usage"]?.boolValue, true)
        let msgs = try XCTUnwrap(body["messages"]?.arrayValue)
        XCTAssertEqual(msgs[0]["role"]?.stringValue, "system")
        XCTAssertEqual(msgs[0]["content"]?.stringValue, "You are Freefall.")
        let parts = try XCTUnwrap(msgs[1]["content"]?.arrayValue)
        XCTAssertEqual(parts[0]["type"]?.stringValue, "text")
        XCTAssertEqual(parts[1]["type"]?.stringValue, "image_url")
        XCTAssertEqual(parts[1]["image_url"]?["url"]?.stringValue, "data:image/jpeg;base64,\(jpeg.base64EncodedString())")

        let tools = try XCTUnwrap(body["tools"]?.arrayValue)
        XCTAssertEqual(tools.count, DesktopToolRegistry.tools.count)
        XCTAssertEqual(tools[0]["type"]?.stringValue, "function")
        XCTAssertEqual(tools[0]["function"]?["name"]?.stringValue, "desktop_observe")
        XCTAssertEqual(tools[0]["function"]?["parameters"]?["type"]?.stringValue, "object")
    }

    func testOllamaNeedsNoKeyHasNoAuthHeaderAndCostsNothing() async throws {
        let transport = FakeTransport([.lines(lines(Samples.ollamaToolCall))])
        let backend = makeBackend(ollama, model: "qwen2.5vl:7b", transport: transport, env: [:])
        try await backend.startSession(config: sessionConfig(model: "qwen2.5vl:7b"))
        let result = try await send(backend, TurnInput(text: "go"))

        let req = await transport.requests[0]
        XCTAssertEqual(req.url?.absoluteString, "http://localhost:11434/v1/chat/completions")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        // "stop" + tool call (Ollama behaviour) is still a tool-use turn; id is synthesized.
        XCTAssertEqual(result.stopReason, .toolUse)
        XCTAssertEqual(result.toolCalls, [ToolCall(id: "t1_call_0", name: "desktop_observe", argumentsJSON: #"{"mode":"ax"}"#)])
        let cost = await backend.lastTurnCostUSD
        XCTAssertEqual(cost, 0)
        XCTAssertEqual(backend.capabilities.costTier, .local)
    }

    func testRemoteHostWithoutKeyThrowsAndOpenRouterUsesItsOwnKey() async throws {
        let router = DirectAPIBackend.Provider.openAICompatible(baseURL: URL(string: "https://openrouter.ai/api/v1")!)
        let none = makeBackend(router, model: "openai/gpt-4o", transport: FakeTransport([]), env: ["OPENAI_API_KEY": "wrong"])
        do { try await none.startSession(config: sessionConfig(model: "openai/gpt-4o")); XCTFail("expected missingAPIKey") }
        catch let e as BackendError { XCTAssertEqual(e, .missingAPIKey(provider: "openrouter.ai")) }

        let transport = FakeTransport([.lines(lines(Samples.openAIStop))])
        let ok = makeBackend(router, model: "openai/gpt-4o", transport: transport)
        try await ok.startSession(config: sessionConfig(model: "openai/gpt-4o"))
        _ = try await send(ok, TurnInput(text: "hi"))
        let req = await transport.requests[0]
        XCTAssertEqual(req.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(TestKeys.openrouter)")
    }

    func testToolResultsBecomeToolMessagesRightAfterAssistantAndImagesDropped() async throws {
        let transport = FakeTransport([.lines(lines(Samples.openAIToolTurn)), .lines(lines(Samples.openAIStop))])
        let backend = makeBackend(openAI, model: "gpt-4o", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
        let first = try await send(backend, TurnInput(text: "go", imageData: jpeg))
        _ = try await send(backend, TurnInput(
            text: "next", imageData: jpeg,
            toolResults: [ToolResult(toolCallID: "call_def", content: "finished"),
                          ToolResult(toolCallID: "call_abc", content: "boom", isError: true)]))
        XCTAssertEqual(first.toolCalls.count, 2)

        let req = await transport.requests[1]
        let msgs = try XCTUnwrap(jsonBody(req)["messages"]?.arrayValue)
        XCTAssertEqual(msgs.map { $0["role"]?.stringValue }, ["system", "user", "assistant", "tool", "tool", "user"])
        XCTAssertEqual(msgs[1]["content"]?.stringValue, "go", "old image dropped; plain string content")
        let calls = try XCTUnwrap(msgs[2]["tool_calls"]?.arrayValue)
        XCTAssertEqual(calls.map { $0["id"]?.stringValue }, ["call_abc", "call_def"])
        XCTAssertEqual(calls[0]["function"]?["arguments"]?.stringValue, #"{"steps": [{"action":"wait","ms":100}]}"#)
        // Results are ordered like the calls, regardless of the order supplied.
        XCTAssertEqual(msgs[3]["tool_call_id"]?.stringValue, "call_abc")
        XCTAssertEqual(msgs[3]["content"]?.stringValue, "Error: boom")
        XCTAssertEqual(msgs[4]["tool_call_id"]?.stringValue, "call_def")
        XCTAssertEqual(msgs[4]["content"]?.stringValue, "finished")
        XCTAssertEqual(msgs[5]["content"]?.arrayValue?.last?["type"]?.stringValue, "image_url")
    }

    func testReasoningContentSurfacesAsThinking() async throws {
        let stream = lines(#"""
        data: {"choices":[{"index":0,"delta":{"reasoning_content":"hmm"},"finish_reason":null}]}

        data: {"choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}]}

        data: [DONE]

        """#)
        let backend = makeBackend(ollama, model: "m", transport: FakeTransport([.lines(stream)]), env: [:])
        try await backend.startSession(config: sessionConfig(model: "m"))
        let sink = EventSink()
        _ = try await send(backend, TurnInput(text: "x"), sink: sink)
        let events = await sink.events
        XCTAssertTrue(events.contains(.thinkingDelta("hmm")))
        XCTAssertTrue(events.contains(.textDelta("ok")))
    }
}
