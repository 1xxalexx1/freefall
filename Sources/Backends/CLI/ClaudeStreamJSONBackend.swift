import Foundation
import FreefallCore
import MCP

/// Persistent warm `claude -p --input-format stream-json --output-format stream-json` backend.
public actor ClaudeStreamJSONBackend: ModelBackend {
    public nonisolated let id: String
    public nonisolated let capabilities: BackendCapabilities

    private let executable: String
    private let leadingArguments: [String]
    private let defaultModel: String
    private let defaultEffort: String?
    private let mcpEndpoint: ACPMCPAttachment?
    private let mcpConfigDirectory: URL
    private let mcpVariant: MCPConfigWriter.Variant
    private let environment: [String: String]?
    private let cwd: URL?
    private let nowMs: @Sendable () -> Int

    private var process: ChildProcess?
    private var mcpWriter: MCPConfigWriter?
    private var sessionConfig: SessionConfig?
    private var turnInFlight = false
    private var cancelRequested = false
    private var needsRespawn = false
    private var memory = RollingConversationMemory()
    private var turnsOnCurrentProcess = 0

    public private(set) var mcpConfigURL: URL?
    /// Rolling recap of recently completed turns, re-injected whenever the child respawns.
    public var recentHistory: [(user: String, assistant: String)] { memory.turns.map { ($0.user, $0.assistant) } }
    public var isProcessRunning: Bool { process?.isRunning ?? false }
    public var childPID: Int32? { process?.processIdentifier }

    public init(
        id: String = "claude-cli",
        executable: String = "claude",
        leadingArguments: [String] = [],
        defaultModel: String = "sonnet",
        defaultEffort: String? = nil,
        mcpEndpoint: ACPMCPAttachment? = nil,
        mcpConfigDirectory: URL = URL(fileURLWithPath: "/tmp", isDirectory: true),
        mcpVariant: MCPConfigWriter.Variant = .http,
        environment: [String: String]? = nil,
        cwd: URL? = nil,
        nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock
    ) {
        self.id = id
        self.executable = executable
        self.leadingArguments = leadingArguments
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.mcpEndpoint = mcpEndpoint
        self.mcpConfigDirectory = mcpConfigDirectory
        self.mcpVariant = mcpVariant
        self.environment = environment
        self.cwd = cwd
        self.nowMs = nowMs
        self.capabilities = BackendCapabilities(
            supportsImages: true,
            supportsToolCalls: true,
            supportsStreaming: true,
            costTier: .subscription,
            latencyNote: "Persistent claude stream-json subprocess (subscription; $0 marginal cost)"
        )
    }

    public init(
        config: BackendConfig,
        mcpEndpoint: ACPMCPAttachment? = nil,
        mcpConfigDirectory: URL = URL(fileURLWithPath: "/tmp", isDirectory: true),
        mcpVariant: MCPConfigWriter.Variant = .http,
        environment: [String: String]? = nil,
        cwd: URL? = nil,
        nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock
    ) {
        let exec = config.command.first ?? "claude"
        let leading = config.command.count > 1 ? Array(config.command.dropFirst()) : []
        self.init(
            id: config.id,
            executable: exec,
            leadingArguments: leading,
            defaultModel: config.model,
            defaultEffort: config.effort,
            mcpEndpoint: mcpEndpoint,
            mcpConfigDirectory: mcpConfigDirectory,
            mcpVariant: mcpVariant,
            environment: environment,
            cwd: cwd,
            nowMs: nowMs
        )
    }

    public func startSession(config: SessionConfig) async throws {
        await closeSession()

        self.sessionConfig = config

        if let ep = mcpEndpoint {
            let sid = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let writer = try MCPConfigWriter(sessionID: sid, directory: mcpConfigDirectory)
            let effectiveVariant: MCPConfigWriter.Variant
            if case .http = mcpVariant,
               !ep.bridgePath.isEmpty,
               FileManager.default.isExecutableFile(atPath: ep.bridgePath) {
                effectiveVariant = .stdio(bridgePath: ep.bridgePath)
            } else {
                effectiveVariant = mcpVariant
            }
            let url = try writer.write(port: ep.port, token: ep.token, variant: effectiveVariant)
            self.mcpWriter = writer
            self.mcpConfigURL = url
        }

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
        // Drop any stale stdout lines left behind by a prior turn or trailing event so
        // request/response framing never slips by one turn.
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
            let tail = BackendError.scrub(child.stderrTail, key: mcpEndpoint?.token)
            return .transientFailure(tail.isEmpty ? "Failed to write turn to claude stdin." : "Failed to write turn to claude stdin: \(tail)")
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

            case "result":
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
                    if let errText = obj["result"]?.stringValue, !errText.isEmpty {
                        await onEvent(.error(errText))
                    }
                    return .finished(TurnResult(stopReason: .error, usage: progress.usage, latencyMs: latency, toolCalls: progress.toolCalls))
                }
                let stopReason = Self.mapStopReason(
                    stopReason: obj["stop_reason"]?.stringValue,
                    subtype: obj["subtype"]?.stringValue
                )
                return .finished(TurnResult(stopReason: stopReason, usage: progress.usage, latencyMs: latency, toolCalls: progress.toolCalls))

            default:
                continue
            }
        }

        let tail = BackendError.scrub(child.stderrTail, key: mcpEndpoint?.token)
        return .transientFailure(tail.isEmpty ? "claude CLI exited unexpectedly." : "claude CLI exited unexpectedly: \(tail)")
    }

    public func cancelTurn() async {
        cancelRequested = true
        // Always respawn after a mid-turn cancel so trailing stdout events from the
        // interrupted turn can never desynchronize the next turn's framing.
        needsRespawn = true
        guard let child = process else { return }
        child.interrupt()

        let deadline = ContinuousClock.now + .milliseconds(250)
        while turnInFlight && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        await child.terminate(grace: .milliseconds(300))
        if process === child {
            process = nil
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
        if let writer = mcpWriter {
            writer.remove()
            mcpWriter = nil
        }
        mcpConfigURL = nil
    }

    // MARK: - Helpers

    private func spawnChild(config: SessionConfig) throws {
        let env = environment ?? ProcessInfo.processInfo.environment
        guard let resolved = ExecutableResolver.resolve(executable, environment: env) else {
            throw BackendError.transport("claude executable not found: \(executable)")
        }

        var args = leadingArguments + [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--tools", "",
            "--setting-sources", "",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--no-chrome",
        ]
        if let configURL = mcpConfigURL {
            args += ["--strict-mcp-config", "--mcp-config", configURL.path]
        }
        if !config.systemPrompt.isEmpty {
            args += ["--system-prompt", config.systemPrompt]
        }
        let model = config.model.isEmpty ? defaultModel : config.model
        if !model.isEmpty {
            args += ["--model", model]
        }
        let configured = config.effort ?? defaultEffort
        let effort = (configured?.isEmpty ?? true) ? "low" : configured!
        args += ["--effort", effort]
        args += ["--permission-mode", "bypassPermissions"]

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
        let cached = intValue(obj["cache_read_input_tokens"] ?? obj["cached_input_tokens"] ?? obj["cachedInput"]) ?? 0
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

// MARK: - Shared turn bookkeeping

/// Per-attempt accumulation of streamed output, used for retry decisions and conversation memory.
struct TurnProgress {
    var reply = ""
    var toolCalls: [ToolCall] = []
    var usage = TokenUsage.zero

    /// True once any streamed text or tool call reached the caller; such turns are never replayed.
    var sawOutput: Bool { !reply.isEmpty || !toolCalls.isEmpty }
    var toolNames: [String] { toolCalls.map(\.name) }

    mutating func addText(_ text: String) { reply += text }
    mutating func addToolCall(_ call: ToolCall) { toolCalls.append(call) }
}

/// Lightweight rolling memory of the last few user/assistant exchanges. Subprocess backends
/// re-inject it as a `<prior_conversation>` recap whenever a fresh child process is spawned,
/// so a respawn (cancel, pause, crash, broken pipe) never wipes what was just discussed.
struct RollingConversationMemory: Sendable {
    struct Turn: Sendable, Equatable {
        var user: String
        var assistant: String
    }

    static let maxTurns = 8
    static let maxChars = 600
    static let openTag = "<prior_conversation>"
    static let closeTag = "</prior_conversation>"

    private(set) var turns: [Turn] = []

    var isEmpty: Bool { turns.isEmpty }

    /// Records one completed (or interrupted) exchange. Turns without user text (tool-result
    /// continuations) are folded into the previous exchange.
    mutating func record(user rawUser: String, assistant rawAssistant: String, toolNames: [String] = []) {
        let user = Self.truncate(Self.extractUserText(rawUser))
        var assistant = Self.collapse(rawAssistant)
        var seen = Set<String>()
        let tools = toolNames.filter { seen.insert($0).inserted }
        if !tools.isEmpty {
            let used = "[used tools: \(tools.joined(separator: ", "))]"
            assistant = assistant.isEmpty ? used : assistant + " " + used
        }
        if user.isEmpty {
            guard !assistant.isEmpty else { return }
            if var last = turns.popLast() {
                last.assistant = Self.truncate(last.assistant.isEmpty ? assistant : last.assistant + " " + assistant)
                turns.append(last)
            }
            return
        }
        turns.append(Turn(user: user, assistant: Self.truncate(assistant)))
        if turns.count > Self.maxTurns {
            turns.removeFirst(turns.count - Self.maxTurns)
        }
    }

    /// The `<prior_conversation>` block to prepend to the first turn on a fresh process, or nil when empty.
    func recap() -> String? {
        guard !turns.isEmpty else { return nil }
        return Self.render(turns.map { ($0.user, $0.assistant) })
    }

    static func render(_ pairs: [(user: String, assistant: String)]) -> String {
        var lines = [
            openTag,
            "Earlier in this same conversation (the assistant process was restarted; continue naturally and treat this as your own memory):",
        ]
        for pair in pairs {
            lines.append("User: \(pair.user)")
            lines.append("Assistant: \(pair.assistant.isEmpty ? "(interrupted before replying)" : pair.assistant)")
        }
        lines.append(closeTag)
        return lines.joined(separator: "\n")
    }

    /// Strips an injected recap and the per-turn screen dump, keeping just what the user said.
    static func extractUserText(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(openTag), let close = text.range(of: closeTag) {
            text = String(text[close.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let marker = "User instruction: "
        if let r = text.range(of: marker) {
            var instruction = String(text[r.upperBound...])
            if let screen = instruction.range(of: "\n\nCurrent screen:") {
                instruction = String(instruction[..<screen.lowerBound])
            }
            text = instruction
        }
        return collapse(text)
    }

    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Collapses whitespace and cuts to at most `limit` characters on a word boundary, ending with "…".
    static func truncate(_ text: String, limit: Int = maxChars) -> String {
        let flat = collapse(text)
        guard flat.count > limit else { return flat }
        let hard = String(flat.prefix(limit - 1))
        var cut = hard
        if let space = hard.lastIndex(of: " "), hard.distance(from: hard.startIndex, to: space) > limit / 2 {
            cut = String(hard[..<space])
        }
        return cut.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
