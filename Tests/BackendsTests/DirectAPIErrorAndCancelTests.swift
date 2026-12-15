import XCTest
@testable import Backends
import FreefallCore

final class DirectAPIErrorAndCancelTests: XCTestCase {
    private let openAI = DirectAPIBackend.Provider.openAICompatible(baseURL: URL(string: "https://api.openai.com/v1")!)

    // MARK: HTTP errors

    func testHTTPErrorsMapToDescriptiveBackendErrorForEveryProvider() async throws {
        let cases: [(DirectAPIBackend.Provider, String)] = [
            (.anthropic, "claude-sonnet-4-5"), (openAI, "gpt-4o"), (.gemini, "gemini-2.5-flash"),
        ]
        let bodies: [Int: String] = [
            401: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#,
            429: #"{"error":{"message":"Rate limit reached","type":"requests","code":"rate_limit_exceeded"}}"#,
            500: "  upstream exploded  \n",
        ]
        for (provider, model) in cases {
            for (status, body) in bodies.sorted(by: { $0.key < $1.key }) {
                let transport = FakeTransport([.lines(status: status, lines(body))])
                let backend = makeBackend(provider, model: model, transport: transport)
                try await backend.startSession(config: sessionConfig(model: model))
                do {
                    _ = try await send(backend, TurnInput(text: "hi"))
                    XCTFail("expected HTTP \(status) for \(provider)")
                } catch let e as BackendError {
                    XCTAssertEqual(e.status, status)
                    guard case .http(_, let b) = e else { return XCTFail("wrong error \(e)") }
                    XCTAssertEqual(b, body.trimmingCharacters(in: .whitespacesAndNewlines))
                    XCTAssertTrue(e.description.hasPrefix("HTTP \(status): "))
                }
            }
        }
    }

    func testErrorBodyEchoingTheKeyIsRedactedAndLongBodiesTrimmed() async throws {
        let body = #"{"error":{"message":"Incorrect API key provided: \#(TestKeys.openai)."}}"#
        let long = String(repeating: "x", count: 3000)
        for (payload, expectTrim) in [(body, false), (long, true)] {
            let backend = makeBackend(openAI, model: "gpt-4o", transport: FakeTransport([.lines(status: 401, [payload])]))
            try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
            do { _ = try await send(backend, TurnInput(text: "hi")); XCTFail() }
            catch let e as BackendError {
                XCTAssertFalse(e.description.contains(TestKeys.openai))
                if expectTrim { XCTAssertLessThan(e.description.count, 600) }
                else { XCTAssertTrue(e.description.contains("[redacted]")) }
            }
        }
    }

    func testNetworkFailureBecomesTransportErrorAndHistoryIsRolledBack() async throws {
        let transport = FakeTransport([.fail(URLError(.notConnectedToInternet)), .lines(lines(Samples.openAIStop))])
        let backend = makeBackend(openAI, model: "gpt-4o", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
        do { _ = try await send(backend, TurnInput(text: "one")); XCTFail() }
        catch let e as BackendError { guard case .transport = e else { return XCTFail("\(e)") } }
        _ = try await send(backend, TurnInput(text: "two"))
        let second = await transport.requests[1]
        let msgs = try XCTUnwrap(jsonBody(second)["messages"]?.arrayValue)
        XCTAssertEqual(msgs.map { $0["role"]?.stringValue }, ["system", "user"])
    }

    // MARK: Cancellation

    func testCancelTurnMidStreamReturnsCancelledPromptlyAndSessionStaysUsable() async throws {
        let transport = FakeTransport([
            .lines(lines(Samples.anthropicTextThenHang), hang: true),
            .lines(lines(Samples.anthropicEndTurn)),
        ])
        let backend = makeBackend(.anthropic, model: "claude-sonnet-4-5", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "claude-sonnet-4-5"))
        let sink = EventSink()
        let task = Task { try await send(backend, TurnInput(text: "long job"), sink: sink) }

        let saw = await sink.waitFor { events in events.contains(.textDelta("Thinking about it")) }
        XCTAssertTrue(saw, "stream never started")
        let t0 = Date()
        await backend.cancelTurn()
        let result = try await task.value
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
        XCTAssertEqual(result.stopReason, .cancelled)
        XCTAssertTrue(result.toolCalls.isEmpty)

        // The underlying stream was released (request cancelled).
        var terminated = 0
        for _ in 0..<200 where terminated == 0 {
            terminated = await transport.terminations
            if terminated == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        XCTAssertGreaterThan(terminated, 0)

        // History was rolled back: the next turn sends just the new message.
        let next = try await send(backend, TurnInput(text: "again"))
        XCTAssertEqual(next.stopReason, .endTurn)
        let second = await transport.requests[1]
        XCTAssertEqual(jsonBody(second)["messages"]?.arrayValue?.count, 1)
    }

    func testCancellingTheCallerTaskCancelsTheRequest() async throws {
        let transport = FakeTransport([.lines(lines(Samples.openAITextThenHang), hang: true)])
        let backend = makeBackend(openAI, model: "gpt-4o", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
        let sink = EventSink()
        let task = Task { try await send(backend, TurnInput(text: "x"), sink: sink) }
        let saw = await sink.waitFor { $0.contains(.textDelta("Working on it")) }
        XCTAssertTrue(saw)
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.stopReason, .cancelled)
    }

    func testCancelWhileWaitingForResponseHeaders() async throws {
        let transport = HangingTransport()
        let backend = DirectAPIBackend(
            id: "t", provider: .anthropic, model: "claude-sonnet-4-5", transport: transport,
            keys: APIKeyResolver(store: nil, environment: TestKeys.env))
        try await backend.startSession(config: sessionConfig(model: "claude-sonnet-4-5"))
        let task = Task { try await send(backend, TurnInput(text: "x")) }
        try await Task.sleep(nanoseconds: 50_000_000)
        await backend.cancelTurn()
        let result = try await task.value
        XCTAssertEqual(result.stopReason, .cancelled)
    }

    func testSecondConcurrentTurnIsRejected() async throws {
        let transport = FakeTransport([.lines(lines(Samples.openAITextThenHang), hang: true)])
        let backend = makeBackend(openAI, model: "gpt-4o", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
        let sink = EventSink()
        let first = Task { try await send(backend, TurnInput(text: "x"), sink: sink) }
        _ = await sink.waitFor { !$0.isEmpty }
        do { _ = try await send(backend, TurnInput(text: "y")); XCTFail() }
        catch let e as BackendError { XCTAssertEqual(e, .turnInFlight) }
        await backend.cancelTurn()
        _ = try await first.value
    }

    func testCloseSessionCancelsAndClearsState() async throws {
        let transport = FakeTransport([.lines(lines(Samples.openAITextThenHang), hang: true)])
        let backend = makeBackend(openAI, model: "gpt-4o", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "gpt-4o"))
        let sink = EventSink()
        let task = Task { try await send(backend, TurnInput(text: "x"), sink: sink) }
        _ = await sink.waitFor { !$0.isEmpty }
        await backend.closeSession()
        let result = try await task.value
        XCTAssertEqual(result.stopReason, .cancelled)
        do { _ = try await send(backend, TurnInput(text: "z")); XCTFail() }
        catch let e as BackendError { XCTAssertEqual(e, .noSession) }
    }
}

/// Never returns response headers; only cancellation ends it.
struct HangingTransport: HTTPStreamingTransport {
    func stream(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>) {
        try await Task.sleep(nanoseconds: 60_000_000_000)
        throw URLError(.timedOut)
    }
}
