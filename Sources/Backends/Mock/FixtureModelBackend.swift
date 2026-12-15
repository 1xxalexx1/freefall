import Foundation
import FreefallCore

/// One scripted step inside a fixture turn.
public enum FixtureEvent: Sendable, Equatable, Codable {
    case text(String)
    case toolCall(name: String, arguments: JSONValue, id: String? = nil)
    case usage(TokenUsage)
    case delay(ms: Int)

    private enum Keys: String, CodingKey { case text, toolCall = "tool_call", usage, delayMs = "delay_ms" }
    private enum CallKeys: String, CodingKey { case name, arguments, id }
    private enum UsageKeys: String, CodingKey { case input, output, cachedInput = "cached_input" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let t = try c.decodeIfPresent(String.self, forKey: .text) {
            self = .text(t)
        } else if c.contains(.toolCall) {
            let k = try c.nestedContainer(keyedBy: CallKeys.self, forKey: .toolCall)
            self = .toolCall(name: try k.decode(String.self, forKey: .name),
                             arguments: try k.decodeIfPresent(JSONValue.self, forKey: .arguments) ?? .object([:]),
                             id: try k.decodeIfPresent(String.self, forKey: .id))
        } else if c.contains(.usage) {
            let k = try c.nestedContainer(keyedBy: UsageKeys.self, forKey: .usage)
            self = .usage(TokenUsage(input: try k.decodeIfPresent(Int.self, forKey: .input) ?? 0,
                                     output: try k.decodeIfPresent(Int.self, forKey: .output) ?? 0,
                                     cachedInput: try k.decodeIfPresent(Int.self, forKey: .cachedInput) ?? 0))
        } else if let ms = try c.decodeIfPresent(Int.self, forKey: .delayMs) {
            self = .delay(ms: ms)
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "fixture event needs one of text, tool_call, usage, delay_ms"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .text(let t): try c.encode(t, forKey: .text)
        case .toolCall(let name, let args, let id):
            var k = c.nestedContainer(keyedBy: CallKeys.self, forKey: .toolCall)
            try k.encode(name, forKey: .name)
            try k.encode(args, forKey: .arguments)
            try k.encodeIfPresent(id, forKey: .id)
        case .usage(let u):
            var k = c.nestedContainer(keyedBy: UsageKeys.self, forKey: .usage)
            try k.encode(u.input, forKey: .input)
            try k.encode(u.output, forKey: .output)
            try k.encode(u.cachedInput, forKey: .cachedInput)
        case .delay(let ms): try c.encode(ms, forKey: .delayMs)
        }
    }
}

public struct FixtureTurn: Sendable, Equatable, Codable {
    /// If set, the incoming turn (text + tool results) must contain this substring.
    public var expectContains: String?
    public var events: [FixtureEvent]
    /// Defaults to `tool_use` when the turn emits a tool call, otherwise `end_turn`.
    public var stopReason: StopReason?

    public init(expectContains: String? = nil, events: [FixtureEvent], stopReason: StopReason? = nil) {
        self.expectContains = expectContains; self.events = events; self.stopReason = stopReason
    }

    private enum CodingKeys: String, CodingKey {
        case expectContains = "expect_contains", events, stopReason = "stop_reason"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        expectContains = try c.decodeIfPresent(String.self, forKey: .expectContains)
        events = try c.decodeIfPresent([FixtureEvent].self, forKey: .events) ?? []
        stopReason = try c.decodeIfPresent(StopReason.self, forKey: .stopReason)
    }
}

public struct FixtureScenario: Sendable, Equatable, Codable {
    public var id: String
    public var turns: [FixtureTurn]
    public init(id: String, turns: [FixtureTurn]) { self.id = id; self.turns = turns }
}

/// Replays a scripted scenario, one fixture turn per `sendTurn`. Backs offline E2E tests and `Freefall --fixture`.
public actor FixtureModelBackend: ModelBackend {
    public nonisolated let id: String
    public nonisolated let capabilities = BackendCapabilities(
        supportsImages: true, supportsToolCalls: true, supportsStreaming: true,
        costTier: .local, latencyNote: "scripted fixture")
    public nonisolated let scenario: FixtureScenario

    private let nowMs: @Sendable () -> Int
    private var nextTurn = 0
    private var cancelRequested = false
    private var sleeper: Task<Void, Never>?
    private var running = false

    public init(scenario: FixtureScenario, id: String? = nil,
                nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock) {
        self.scenario = scenario
        self.id = id ?? "fixture-\(scenario.id)"
        self.nowMs = nowMs
    }

    public init(json: Data, id: String? = nil,
                nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock) throws {
        let scenario: FixtureScenario
        do { scenario = try JSONDecoder().decode(FixtureScenario.self, from: json) }
        catch { throw BackendError.fixture("cannot parse scenario: \(error)") }
        self.init(scenario: scenario, id: id, nowMs: nowMs)
    }

    public init(contentsOf url: URL, id: String? = nil,
                nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock) throws {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw BackendError.fixture("cannot read \(url.lastPathComponent): \(error.localizedDescription)") }
        try self.init(json: data, id: id, nowMs: nowMs)
    }

    /// Index of the next fixture turn to replay.
    public var turnsReplayed: Int { nextTurn }

    public func startSession(config: SessionConfig) async throws {
        nextTurn = 0
        cancelRequested = false
    }

    public func sendTurn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult {
        guard !running else { throw BackendError.turnInFlight }
        guard nextTurn < scenario.turns.count else {
            throw BackendError.fixture("scenario '\(scenario.id)' has no turn \(nextTurn + 1) (only \(scenario.turns.count))")
        }
        let index = nextTurn
        let fixture = scenario.turns[index]
        if let needle = fixture.expectContains {
            let haystack = ([turn.text] + turn.toolResults.map(\.content)).joined(separator: "\n")
            guard haystack.contains(needle) else {
                throw BackendError.fixture("turn \(index + 1) expected input containing '\(needle)'")
            }
        }
        nextTurn += 1
        running = true
        cancelRequested = false
        defer { running = false }

        let started = nowMs()
        var usage = TokenUsage.zero
        var calls: [ToolCall] = []

        for event in fixture.events {
            if cancelRequested || Task.isCancelled { break }
            switch event {
            case .text(let t):
                await onEvent(.textDelta(t))
            case .toolCall(let name, let args, let givenID):
                let call = ToolCall(id: givenID ?? "fx\(index + 1)_call\(calls.count + 1)", name: name,
                                    argumentsJSON: (try? args.jsonString()) ?? "{}")
                calls.append(call)
                await onEvent(.toolCall(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON))
            case .usage(let u):
                usage = usage + u
                await onEvent(.usage(u))
            case .delay(let ms):
                await sleep(ms: ms)
            }
        }

        let latency = max(0, nowMs() - started)
        if cancelRequested || Task.isCancelled {
            return TurnResult(stopReason: .cancelled, usage: usage, latencyMs: latency, toolCalls: [])
        }
        let stop = fixture.stopReason ?? (calls.isEmpty ? .endTurn : .toolUse)
        return TurnResult(stopReason: stop, usage: usage, latencyMs: latency, toolCalls: calls)
    }

    public func cancelTurn() async {
        cancelRequested = true
        sleeper?.cancel()
    }

    public func closeSession() async {
        cancelRequested = true
        sleeper?.cancel()
    }

    /// Sleeps in a task that `cancelTurn()` (or cancelling the caller) can interrupt immediately.
    private func sleep(ms: Int) async {
        guard ms > 0 else { return }
        let task = Task<Void, Never> { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
        sleeper = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        sleeper = nil
    }
}
