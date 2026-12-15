import Foundation
import XCTest
@testable import Backends
import FreefallCore

actor FakeTransport: HTTPStreamingTransport {
    enum Reply {
        case lines(status: Int = 200, [String], hang: Bool = false)
        case fail(Error)
    }

    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []
    private(set) var terminations = 0

    init(_ replies: [Reply]) { self.replies = replies }

    func stream(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.cannotConnectToHost) }
        switch replies.removeFirst() {
        case .fail(let e): throw e
        case .lines(let status, let lines, let hang):
            let stream = AsyncThrowingStream<String, Error> { c in
                for l in lines { c.yield(l) }
                if !hang { c.finish() }
                c.onTermination = { [weak self] _ in Task { await self?.noteTermination() } }
            }
            return (status, stream)
        }
    }

    private func noteTermination() { terminations += 1 }
}

actor EventSink {
    private(set) var events: [AgentEvent] = []
    func add(_ e: AgentEvent) { events.append(e) }

    var text: String {
        events.compactMap { if case .textDelta(let t) = $0 { return t }; return nil }.joined()
    }

    func waitFor(timeout: Double = 3, _ predicate: @Sendable ([AgentEvent]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(events) { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return predicate(events)
    }
}

final class TickingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = 1000
    private let step: Int
    init(step: Int) { self.step = step }
    func now() -> Int { lock.lock(); defer { lock.unlock() }; let v = t; t += step; return v }
}

final class FakeSecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String]
    var failReads = false
    init(_ items: [String: String] = [:]) { self.items = items }
    func secret(for account: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        if failReads { throw KeychainError.unexpectedStatus(-25293) }
        return items[account]
    }
    func setSecret(_ value: String, for account: String) throws { lock.lock(); items[account] = value; lock.unlock() }
    func removeSecret(for account: String) throws { lock.lock(); items[account] = nil; lock.unlock() }
}

enum TestKeys {
    static let anthropic = "sk-ant-TESTKEY-anthropic-0001"
    static let openai = "sk-TESTKEY-openai-0002"
    static let gemini = "AIza-TESTKEY-gemini-0003"
    static let openrouter = "sk-or-TESTKEY-openrouter-0004"
    static let env: [String: String] = [
        "ANTHROPIC_API_KEY": anthropic, "OPENAI_API_KEY": openai, "GEMINI_API_KEY": gemini,
        "OPENROUTER_API_KEY": openrouter,
    ]
}

/// Splits like the transport does: one entry per line, blank lines (event terminators) preserved.
func lines(_ s: String) -> [String] { s.components(separatedBy: "\n") }

func makeBackend(_ provider: DirectAPIBackend.Provider, model: String, transport: FakeTransport,
                 env: [String: String] = TestKeys.env, store: (any SecretStoring)? = nil,
                 clock: TickingClock = TickingClock(step: 250)) -> DirectAPIBackend {
    DirectAPIBackend(id: "test", provider: provider, model: model, transport: transport,
                     keys: APIKeyResolver(store: store, environment: env), nowMs: { clock.now() })
}

func sessionConfig(model: String, tools: [ToolDefinition]? = nil) -> SessionConfig {
    SessionConfig(systemPrompt: "You are Freefall.", model: model,
                  tools: tools ?? DesktopToolRegistry.tools.map(\.asToolDefinition))
}

func jsonBody(_ r: URLRequest, file: StaticString = #filePath, line: UInt = #line) -> JSONValue {
    guard let data = r.httpBody, let v = try? JSONDecoder().decode(JSONValue.self, from: data) else {
        XCTFail("request has no JSON body", file: file, line: line)
        return .null
    }
    return v
}

func send(_ backend: DirectAPIBackend, _ turn: TurnInput, sink: EventSink = EventSink()) async throws -> TurnResult {
    try await backend.sendTurn(turn) { await sink.add($0) }
}

let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])
