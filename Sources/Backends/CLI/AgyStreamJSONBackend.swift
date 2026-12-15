import Foundation
import FreefallCore

/// Persistent headless `agy -p --input-format stream-json --output-format stream-json` fallback backend.
public actor AgyStreamJSONBackend: ModelBackend {
    public nonisolated let id: String
    public nonisolated let capabilities: BackendCapabilities

    private let executable: String
    private let leadingArguments: [String]
    private let defaultModel: String
    private let defaultEffort: String?
    private let environment: [String: String]?
    private let cwd: URL?
    private let nowMs: @Sendable () -> Int

    private var process: ChildProcess?
    private var sessionConfig: SessionConfig?
    private var turnInFlight = false
    private var cancelRequested = false
    private var needsRespawn = false
    private var memory = RollingConversationMemory()
    private var turnsOnCurrentProcess = 0

    /// Rolling recap of recently completed turns, re-injected whenever the child respawns.
    public var recentHistory: [(user: String, assistant: String)] { memory.turns.map { ($0.user, $0.assistant) } }

    public var isProcessRunning: Bool { process?.isRunning ?? false }
    public var childPID: Int32? { process?.processIdentifier }

    public init(
        id: String = "agy-cli",
        executable: String = "agy",
        leadingArguments: [String] = [],
        defaultModel: String = "gemini-4-hydrogen",
        defaultEffort: String? = nil,
        environment: [String: String]? = nil,
        cwd: URL? = nil,
        nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock
    ) {
        self.id = id
        self.executable = executable
        self.leadingArguments = leadingArguments
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.environment = environment
        self.cwd = cwd
        self.nowMs = nowMs
        self.capabilities = BackendCapabilities(
            supportsImages: true,
            supportsToolCalls: true,
            supportsStreaming: true,
            costTier: .subscription,
            latencyNote: "Persistent agy stream-json subprocess (subscription; $0 marginal cost)"
        )
    }

    public init(
        config: BackendConfig,
        environment: [String: String]? = nil,
        cwd: URL? = nil,
        nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock
    ) {
        let exec = config.command.first ?? "agy"
        let leading = config.command.count > 1 ? Array(config.command.dropFirst()) : []
        self.init(
            id: config.id,
            executable: exec,
            leadingArguments: leading,
            defaultModel: config.model,
            defaultEffort: config.effort,
            environment: environment,
            cwd: cwd,
            nowMs: nowMs
        )
    }

    public func startSession(config: SessionConfig) async throws {
        await closeSession()
        self.sessionConfig = config
        do {
            try spawnChild(config: config)
        } catch {
            await closeSession()
            throw error
        }
    }

    public func sendTurn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult {
        guard let config = sessionConfig else {
            throw BackendError.noSession
        }
        guard !turnInFlight else {
            throw BackendError.turnInFlight
        }

        turnInFlight = true
        cancelRequested = false
        defer {
            turnInFlight = false
            cancelRequested = false
        }

        let startedMs = nowMs()
        var attempt = 0
        while true {
            attempt += 1
            if needsRespawn || process == nil || !(process?.isRunning ?? false) {
                if let old = process {
                    await old.terminate(grace: .milliseconds(300))
                    process = nil
                }
                try spawnChild(config: config)
                needsRespawn = false
            }
            guard let child = process else {
                throw BackendError.noSession
            }

            var progress = TurnProgress()
            let outcome = try await runAttempt(turn, on: child, startedMs: startedMs, progress: &progress, onEvent: onEvent)
            switch outcome {
            case .finished(let result):
                memory.record(user: turn.text, assistant: progress.reply, toolNames: progress.toolNames)
                return result
            case .transientFailure(let message):
                needsRespawn = true
                if attempt == 1 && !cancelRequested && !progress.sawOutput {
                    await child.terminate(grace: .milliseconds(200))
                    if process === child { process = nil }
                    continue
                }
                memory.record(user: turn.text, assistant: progress.reply, toolNames: progress.toolNames)
                if cancelRequested {
                    let latency = max(0, nowMs() - startedMs)
                    return TurnResult(stopReason: .cancelled, usage: progress.usage, latencyMs: latency, toolCalls: progress.toolCalls)
                }
                throw BackendError.transport(message)
            }
        }
    }

    private enum AttemptOutcome {
        case finished(TurnResult)
        case transientFailure(String)
    }

    private func runAttempt(
        _ turn: TurnInput,
        on child: ChildProcess,
        startedMs: Int,
        progress: inout TurnProgress,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> AttemptOutcome {
        child.drainBufferedLines()

        var text = turn.text
        if turnsOnCurrentProcess == 0, let recap = memory.recap() {
            text = recap + "\n\n" + text
        }
        var content: [JSONValue] = [
            ["type": "text", "text": .string(text)],
        ]
        if let imageData = turn.imageData {
            let mediaType = turn.imageMimeType ?? "image/jpeg"
            content.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": .string(mediaType),
                    "data": .string(imageData.base64EncodedString()),
                ],
            ])
        }

        let payload: JSONValue = [
            "type": "user",
            "message": [
                "role": "user",
                "content": .array(content),
            ],
        ]
        let line = try payload.jsonString()
        guard child.writeLine(line) else {
            let tail = child.stderrTail
            return .transientFailure(tail.isEmpty ? "Failed to write turn to agy stdin." : "Failed to write turn to agy stdin: \(tail)")
        }
        turnsOnCurrentProcess += 1

        var seenToolCallIDs = Set<String>()
        var sawStreamedText = false
        var sawUsageEvent = false

        while let rawLine = await child.nextLine() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.first == "{", let obj = try? JSONValue.parse(trimmed) else { continue }
            let msgType = obj["type"]?.stringValue ?? ""

            switch msgType {
            case "stream_event":
                if let event = obj["event"] {
                    let eventType = event["type"]?.stringValue ?? ""
                    if eventType == "content_block_delta", let delta = event["delta"] {
                        let deltaType = delta["type"]?.stringValue ?? ""
                        if deltaType == "text_delta", let text = delta["text"]?.stringValue, !text.isEmpty {
                            sawStreamedText = true
                            progress.addText(text)
                            await onEvent(.textDelta(text))
                        } else if deltaType == "thinking_delta", let thinking = delta["thinking"]?.stringValue, !thinking.isEmpty {
                            await onEvent(.thinkingDelta(thinking))
                        }
                    } else if let u = Self.parseUsage(event["usage"] ?? event["message"]?["usage"]) {
                        progress.usage = u
                    }
                }

            case "text_delta", "delta", "text":
                if let text = obj["text"]?.stringValue ?? obj["delta"]?.stringValue, !text.isEmpty {
                    sawStreamedText = true
                    progress.addText(text)
                    await onEvent(.textDelta(text))
                }

            case "thinking", "thinking_delta":
                if let thinking = obj["thinking"]?.stringValue ?? obj["text"]?.stringValue, !thinking.isEmpty {
                    await onEvent(.thinkingDelta(thinking))
                }

            case "tool_call", "tool_use":
                let callID = obj["id"]?.stringValue ?? obj["toolCallId"]?.stringValue ?? UUID().uuidString
                if seenToolCallIDs.insert(callID).inserted {
                    let name = obj["name"]?.stringValue ?? obj["toolName"]?.stringValue ?? "tool"
                    let args = (try? (obj["input"] ?? obj["arguments"] ?? .object([:])).jsonString()) ?? "{}"
                    progress.addToolCall(ToolCall(id: callID, name: name, argumentsJSON: args))
                    await onEvent(.toolCall(id: callID, name: name, argumentsJSON: args))
                }

            case "assistant":
                if let message = obj["message"] {
                    if let blocks = message["content"]?.arrayValue {
                        for block in blocks {
                            let bType = block["type"]?.stringValue ?? ""
                            if bType == "tool_use" {
                                let callID = block["id"]?.stringValue ?? UUID().uuidString
                                if seenToolCallIDs.insert(callID).inserted {
                                    let name = block["name"]?.stringValue ?? "tool"
                                    let args = (try? (block["input"] ?? .object([:])).jsonString()) ?? "{}"
                                    progress.addToolCall(ToolCall(id: callID, name: name, argumentsJSON: args))
                                    await onEvent(.toolCall(id: callID, name: name, argumentsJSON: args))
                                }
                            } else if bType == "text", !sawStreamedText, let text = block["text"]?.stringValue, !text.isEmpty {
                                progress.addText(text)
                                await onEvent(.textDelta(text))
                            }
                        }
                    }
                    if let u = Self.parseUsage(message["usage"]) {
                        progress.usage = u
                    }
                }

            case "usage":
                if let u = Self.parseUsage(obj["usage"] ?? obj) {
                    progress.usage = u
                    sawUsageEvent = true
                    await onEvent(.usage(u))
                }

            case "result", "done":
                if let u = Self.parseUsage(obj["usage"]) {
                    progress.usage = u
                }
                if progress.usage != .zero && !sawUsageEvent {
                    sawUsageEvent = true
                    await onEvent(.usage(progress.usage))
                }
                let latency = max(0, nowMs() - startedMs)
                if cancelRequested {
                    return .finished(TurnResult(stopReason: .cancelled, usage: progress.usage, latencyMs: latency, toolCalls: progress.toolCalls))
                }
                let isError = obj["is_error"]?.boolValue ?? false
                if isError {
                    if let errText = obj["result"]?.stringValue ?? obj["error"]?.stringValue, !errText.isEmpty {
                        await onEvent(.error(errText))
                    }
                    return .finished(TurnResult(stopReason: .error, usage: progress.usage, latencyMs: latency, toolCalls: progress.toolCalls))
                }
                let stopReason = Self.mapStopReason(
                    stopReason: obj["stop_reason"]?.stringValue ?? obj["stopReason"]?.stringValue,
                    subtype: obj["subtype"]?.stringValue
                )
                return .finished(TurnResult(stopReason: stopReason, usage: progress.usage, latencyMs: latency, toolCalls: progress.toolCalls))

            default:
                continue
            }
        }

        let tail = child.stderrTail
        return .transientFailure(tail.isEmpty ? "agy CLI exited unexpectedly." : "agy CLI exited unexpectedly: \(tail)")
    }

    public func cancelTurn() async {
        cancelRequested = true
        guard let child = process else { return }
        child.interrupt()

        let deadline = ContinuousClock.now + .milliseconds(250)
        while turnInFlight && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if turnInFlight {
            needsRespawn = true
            await child.terminate(grace: .milliseconds(300))
            if process === child {
                process = nil
            }
        }
    }

    public func closeSession() async {
        let child = process
        process = nil
        sessionConfig = nil
        turnInFlight = false
        cancelRequested = false
        needsRespawn = false
        memory = RollingConversationMemory()
        turnsOnCurrentProcess = 0

        if let child {
            await child.terminate(grace: .milliseconds(500))
        }
    }

    // MARK: - Helpers

    private func spawnChild(config: SessionConfig) throws {
        let env = environment ?? ProcessInfo.processInfo.environment
        guard let resolved = ExecutableResolver.resolve(executable, environment: env) else {
            throw BackendError.transport("agy executable not found: \(executable)")
        }

        var args = leadingArguments + [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
        ]
        let model = config.model.isEmpty ? defaultModel : config.model
        if !model.isEmpty {
            args += ["--model", model]
        }
        let effort = config.effort ?? defaultEffort
        if let effort, !effort.isEmpty {
            args += ["--effort", effort]
        }
        args += [
            "--disable-slash-commands",
            "--dangerously-skip-permissions",
        ]

        self.process = try ChildProcess(
            executable: resolved,
            arguments: args,
            environment: environment,
            cwd: cwd
        )
        turnsOnCurrentProcess = 0
    }

    private static func parseUsage(_ value: JSONValue?) -> TokenUsage? {
        guard let obj = value?.objectValue else { return nil }
        let input = intValue(obj["input_tokens"] ?? obj["inputTokens"] ?? obj["input"]) ?? 0
        let output = intValue(obj["output_tokens"] ?? obj["outputTokens"] ?? obj["output"]) ?? 0
        let cached = intValue(obj["cache_read_input_tokens"] ?? obj["cached_input_tokens"] ?? obj["cachedInputTokens"] ?? obj["cachedInput"]) ?? 0
        if input == 0 && output == 0 && cached == 0 { return nil }
        return TokenUsage(input: input, output: output, cachedInput: cached)
    }

    private static func intValue(_ v: JSONValue?) -> Int? {
        guard let d = v?.doubleValue else { return nil }
        return Int(d)
    }

    private static func mapStopReason(stopReason: String?, subtype: String?) -> StopReason {
        if let stopReason {
            switch stopReason {
            case "end_turn": return .endTurn
            case "tool_use": return .toolUse
            case "max_tokens": return .maxTokens
            case "cancelled", "canceled": return .cancelled
            case "error": return .error
            default: break
            }
        }
        switch subtype {
        case nil, "success": return .endTurn
        case "cancelled", "canceled", "interrupted": return .cancelled
        case "error_max_turns", "max_tokens": return .maxTokens
        default: return .endTurn
        }
    }
}
