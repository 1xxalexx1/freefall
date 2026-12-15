import XCTest
@testable import Backends
import FreefallCore

final class DirectAPIGeminiTests: XCTestCase {
    private let model = "gemini-2.5-flash"

    func testStreamReplayFunctionCallAndUsage() async throws {
        let transport = FakeTransport([.lines(lines(Samples.geminiToolTurn))])
        let backend = makeBackend(.gemini, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        let sink = EventSink()
        let result = try await send(backend, TurnInput(text: "scroll"), sink: sink)

        XCTAssertEqual(result.stopReason, .toolUse)
        XCTAssertEqual(result.toolCalls.count, 1)
        XCTAssertEqual(result.toolCalls[0].name, "desktop_act_batch")
        let args = try JSONValue.parse(result.toolCalls[0].argumentsJSON)
        XCTAssertEqual(args["steps"]?.arrayValue?.first?["action"]?.stringValue, "scroll")
        XCTAssertEqual(args["steps"]?.arrayValue?.first?["dy"]?.doubleValue, -300)
        XCTAssertEqual(result.usage, TokenUsage(input: 300, output: 40, cachedInput: 600))
        let text = await sink.text
        XCTAssertEqual(text, "Scrolling down.")
        // gemini-2.5-flash: (300*0.30 + 40*2.5 + 600*0.075) / 1e6
        let cost = await backend.lastTurnCostUSD
        XCTAssertEqual(cost, 0.000235, accuracy: 1e-10)
    }

    func testRequestKeyInHeaderNotURLInlineDataAndToolShape() async throws {
        let transport = FakeTransport([.lines(lines(Samples.geminiEnd))])
        let backend = makeBackend(.gemini, model: model, transport: transport)
        let extra = ToolDefinition(name: "strict", description: "d", inputSchema: [
            "type": "object", "additionalProperties": false,
            "properties": ["a": ["type": "string", "additionalProperties": false]]])
        try await backend.startSession(config: sessionConfig(
            model: model, tools: DesktopToolRegistry.tools.map(\.asToolDefinition) + [extra]))
        _ = try await send(backend, TurnInput(text: "look", imageData: jpeg))

        let req = await transport.requests[0]
        let url = try XCTUnwrap(req.url?.absoluteString)
        XCTAssertEqual(url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
        XCTAssertFalse(url.contains(TestKeys.gemini))
        XCTAssertFalse(url.contains("key="))
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), TestKeys.gemini)

        let body = jsonBody(req)
        XCTAssertEqual(body["systemInstruction"]?["parts"]?.arrayValue?.first?["text"]?.stringValue, "You are Freefall.")
        let parts = try XCTUnwrap(body["contents"]?.arrayValue?.first?["parts"]?.arrayValue)
        XCTAssertEqual(body["contents"]?.arrayValue?.first?["role"]?.stringValue, "user")
        XCTAssertEqual(parts[0]["inlineData"]?["mimeType"]?.stringValue, "image/jpeg")
        XCTAssertEqual(parts[0]["inlineData"]?["data"]?.stringValue, jpeg.base64EncodedString())
        XCTAssertEqual(parts[1]["text"]?.stringValue, "look")

        let decls = try XCTUnwrap(body["tools"]?.arrayValue?.first?["functionDeclarations"]?.arrayValue)
        XCTAssertEqual(decls.count, DesktopToolRegistry.tools.count + 1)
        let clear = try XCTUnwrap(decls.first { $0["name"]?.stringValue == "desktop_clear_annotations" })
        XCTAssertNil(clear["parameters"], "empty-object schema must be omitted for Gemini")
        let act = try XCTUnwrap(decls.first { $0["name"]?.stringValue == "desktop_act_batch" })
        XCTAssertEqual(act["parameters"]?["type"]?.stringValue, "object")
        let strict = try XCTUnwrap(decls.first { $0["name"]?.stringValue == "strict" })
        XCTAssertNil(strict["parameters"]?["additionalProperties"])
        XCTAssertNil(strict["parameters"]?["properties"]?["a"]?["additionalProperties"])
    }

    func testFunctionResponsePairingByNameAndThoughtSignatureEchoed() async throws {
        let transport = FakeTransport([.lines(lines(Samples.geminiToolTurn)), .lines(lines(Samples.geminiEnd))])
        let backend = makeBackend(.gemini, model: model, transport: transport)
        try await backend.startSession(config: sessionConfig(model: model))
        let first = try await send(backend, TurnInput(text: "scroll", imageData: jpeg))
        _ = try await send(backend, TurnInput(text: "", toolResults: [
            ToolResult(toolCallID: first.toolCalls[0].id, content: "scrolled")]))

        let req = await transport.requests[1]
        let contents = try XCTUnwrap(jsonBody(req)["contents"]?.arrayValue)
        XCTAssertEqual(contents.map { $0["role"]?.stringValue }, ["user", "model", "user"])
        XCTAssertEqual(contents[0]["parts"]?.arrayValue?.map { $0["text"]?.stringValue }, ["scroll"], "old image dropped")
        let modelParts = try XCTUnwrap(contents[1]["parts"]?.arrayValue)
        XCTAssertEqual(modelParts[0]["text"]?.stringValue, "Scrolling down.")
        XCTAssertEqual(modelParts[1]["functionCall"]?["name"]?.stringValue, "desktop_act_batch")
        XCTAssertEqual(modelParts[1]["thoughtSignature"]?.stringValue, "sig-1")
        let resp = try XCTUnwrap(contents[2]["parts"]?.arrayValue?.first?["functionResponse"])
        XCTAssertEqual(resp["name"]?.stringValue, "desktop_act_batch")
        XCTAssertEqual(resp["response"]?["output"]?.stringValue, "scrolled")
    }

    func testStreamErrorPayload() async throws {
        let stream = lines(#"""
        data: {"error":{"code":503,"message":"The model is overloaded.","status":"UNAVAILABLE"}}

        """#)
        let backend = makeBackend(.gemini, model: model, transport: FakeTransport([.lines(stream)]))
        try await backend.startSession(config: sessionConfig(model: model))
        do { _ = try await send(backend, TurnInput(text: "x")); XCTFail("expected error") }
        catch let e as BackendError { XCTAssertEqual(e, .stream("UNAVAILABLE: The model is overloaded.")) }
    }
}
