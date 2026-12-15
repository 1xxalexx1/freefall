import Foundation
import FreefallCore
import MCP

/// Local Freefall Desktop MCP server attachment details for ACP and CLI backends.
public struct ACPMCPAttachment: Sendable, Equatable {
    public var port: UInt16
    public var token: String
    public var bridgePath: String

    public init(port: UInt16, token: String, bridgePath: String) {
        self.port = port
        self.token = token
        self.bridgePath = bridgePath
    }
}

/// Generic Agent Client Protocol (ACP) backend over JSON-RPC 2.0 stdio.
/// Works with `agy acp`, `claude-agent-acp`, and any other ACP-compliant subprocess.
public actor GenericACPBackend: ModelBackend {
    public nonisolated let id: String
    public nonisolated let capabilities: BackendCapabilities

    private let command: [String]
    private let defaultModel: String
    private let cwd: URL
    private let mcpEndpoint: ACPMCPAttachment?
    private let environment: [String: String]?
    private let nowMs: @Sendable () -> Int

    private var process: ChildProcess?
    private var nextRequestID = 1
    private var turnInFlight = false
    private var cancelRequested = false
    private var sessionConfig: SessionConfig?
    private var needsRespawn = false
    private var memory = RollingConversationMemory()
    private var turnsOnCurrentProcess = 0

    /// Rolling recap of recently completed turns, re-injected whenever the subprocess respawns.
    public var recentHistory: [(user: String, assistant: String)] { memory.turns.map { ($0.user, $0.assistant) } }

    public private(set) var sessionID: String?
    public private(set) var supportsInlineImages = false
    public private(set) var supportsHTTPMCP = false

    public var isProcessRunning: Bool { process?.isRunning ?? false }
    public var childPID: Int32? { process?.processIdentifier }

    public init(
        id: String = "acp",
        command: [String],
        defaultModel: String = "",
        cwd: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        mcpEndpoint: ACPMCPAttachment? = nil,
        environment: [String: String]? = nil,
        nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock
    ) {
        self.id = id
        self.command = command
        self.defaultModel = defaultModel
        self.cwd = cwd
        self.mcpEndpoint = mcpEndpoint
        self.environment = environment
        self.nowMs = nowMs
        self.capabilities = BackendCapabilities(
            supportsImages: true,
            supportsToolCalls: true,
            supportsStreaming: true,
            costTier: .subscription,
            latencyNote: "Persistent ACP subprocess (subscription; $0 marginal cost)"
        )
    }

    public init(
        config: BackendConfig,
        cwd: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        mcpEndpoint: ACPMCPAttachment? = nil,
        environment: [String: String]? = nil,
        nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock
    ) {
        self.init(
            id: config.id,
            command: config.command,
            defaultModel: config.model,
            cwd: cwd,
            mcpEndpoint: mcpEndpoint,
            environment: environment,
            nowMs: nowMs
        )
    }

    public func startSession(config: SessionConfig) async throws {
        await closeSession()
        sessionConfig = config
        do {
            try await spawnAndHandshake(config: config)
        } catch {
            await closeSession()
            throw error
        }
    }

    /// Launches the ACP subprocess and runs initialize + session/new (+ model selection).
    /// On failure the half-started child is terminated; the caller decides whether the session survives.
    private func spawnAndHandshake(config: SessionConfig) async throws {
        guard let executableName = command.first, !executableName.isEmpty else {
            throw BackendError.unsupportedConfig("ACP backend requires a non-empty command.")
        }
        let env = environment ?? ProcessInfo.processInfo.environment
        guard let resolved = ExecutableResolver.resolve(executableName, environment: env) else {
            throw BackendError.transport("ACP executable not found: \(executableName)")
        }

        let child = try ChildProcess(
            executable: resolved,
            arguments: Array(command.dropFirst()),
            environment: environment,
            cwd: cwd
        )
        self.process = child
        self.nextRequestID = 1
        self.sessionID = nil
        self.turnsOnCurrentProcess = 0

        do {
            // 1. initialize (protocolVersion MUST be integer 1)
            let initParams: JSONValue = [
                "protocolVersion": 1,
                "clientCapabilities": [:],
                "clientInfo": ["name": "freefall", "version": "0.1.0"],
            ]
            let initResult = try await sendRPCRequest(method: "initialize", params: initParams)
            let agentCaps = initResult["agentCapabilities"]
            self.supportsInlineImages = agentCaps?["promptCapabilities"]?["image"]?.boolValue ?? false
            self.supportsHTTPMCP = agentCaps?["mcpCapabilities"]?["http"]?.boolValue ?? false

            // 2. session/new
            var mcpServers: [JSONValue] = []
            if let ep = mcpEndpoint {
                let url = "http://127.0.0.1:\(ep.port)/mcp"
                if supportsHTTPMCP {
                    mcpServers.append([
                        "type": "http",
                        "name": "freefall-desktop",
                        "url": .string(url),
                        "headers": [
                            ["name": "Authorization", "value": .string("Bearer \(ep.token)")],
                        ],
                    ])
                } else {
                    mcpServers.append([
                        "name": "freefall-desktop",
                        "command": .string(ep.bridgePath),
                        "args": ["--url", .string(url), "--token", .string(ep.token)],
                        "env": [],
                    ])
                }
            }

            let newSessionParams: JSONValue = [
                "cwd": .string(cwd.path),
                "mcpServers": .array(mcpServers),
            ]
            let newSessionResult = try await sendRPCRequest(method: "session/new", params: newSessionParams)
            guard let sid = newSessionResult["sessionId"]?.stringValue, !sid.isEmpty else {
                throw BackendError.stream("ACP session/new response missing sessionId.")
            }
            self.sessionID = sid

            // 3. Optional model selection
            let targetModel = config.model.isEmpty ? defaultModel : config.model
            if !targetModel.isEmpty {
                let hasModelConfigOption = Self.configOptionsIncludeModel(newSessionResult["configOptions"])
                do {
                    if hasModelConfigOption {
                        _ = try await sendRPCRequest(
                            method: "session/set_config_option",
                            params: ["sessionId": .string(sid), "configId": "model", "value": .string(targetModel)]
                        )
                    } else {
                        _ = try await sendRPCRequest(
                            method: "session/set_model",
                            params: ["sessionId": .string(sid), "modelId": .string(targetModel)]
                        )
                    }
                } catch let rpcErr as JSONRPCError where rpcErr.code == JSONRPCError.methodNotFoundCode {
                    // Gracefully ignore -32601 method-not-found on agents that do not support model switching.
                }
            }
        } catch {
            if process === child { process = nil }
            sessionID = nil
            await child.terminate(grace: .milliseconds(300))
            if let rpcErr = error as? JSONRPCError {
                throw BackendError.stream("ACP handshake error \(rpcErr.code): \(rpcErr.message)")
            }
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
        if needsRespawn || process == nil || sessionID == nil || !(process?.isRunning ?? false) {
            if let old = process {
                process = nil
                await old.terminate(grace: .milliseconds(300))
            }
            try await spawnAndHandshake(config: config)
            needsRespawn = false
        }
        guard let child = process, let sid = sessionID else {
            throw BackendError.noSession
        }

        turnInFlight = true
        cancelRequested = false
        defer {
            turnInFlight = false
            cancelRequested = false
        }

        let startedMs = nowMs()
        var ephemeralFramePath: String?
        defer {
            if let path = ephemeralFramePath {
                unlink(path)
            }
        }

        var promptText = turn.text
        if turnsOnCurrentProcess == 0, let recap = memory.recap() {
            promptText = recap + "\n\n" + promptText
        }
        var blocks: [JSONValue] = [
            ["type": "text", "text": .string(promptText)],
        ]
        if let imageData = turn.imageData {
            let mimeType = turn.imageMimeType ?? "image/jpeg"
            if supportsInlineImages {
                blocks.append([
                    "type": "image",
                    "mimeType": .string(mimeType),
                    "data": .string(imageData.base64EncodedString()),
                ])
            } else {
                let path = try Self.writeEphemeralFrame(imageData)
                ephemeralFramePath = path
                blocks.append([
                    "type": "text",
                    "text": .string("Attached screen frame path: \(path)"),
                ])
            }
        }

        let requestID = allocateID()
        let req = JSONRPCRequest(
            id: requestID,
            method: "session/prompt",
            params: ["sessionId": .string(sid), "prompt": .array(blocks)]
        )
        do {
            try writeMessage(.request(req), to: child)
        } catch {
            needsRespawn = true
            throw error
        }
        turnsOnCurrentProcess += 1

        var usage = TokenUsage.zero
        var toolCalls: [ToolCall] = []
        let reply = ReplyAccumulator()
        defer {
            memory.record(user: turn.text, assistant: reply.text, toolNames: toolCalls.map(\.name))
        }
        let trackingOnEvent: @Sendable (AgentEvent) async -> Void = { event in
            if case .textDelta(let t) = event { reply.append(t) }
            await onEvent(event)
        }

        while let line = await child.nextLine() {
            guard let msg = decodeJSONRPCLine(line) else { continue }
            switch msg {
            case .notification(let notif):
                if notif.method == "session/update", let params = notif.params {
                    await handleSessionUpdate(params, usage: &usage, toolCalls: &toolCalls, onEvent: trackingOnEvent)
                }

            case .request(let incoming):
                try handleServerRequest(incoming, on: child)

            case .response(let resp):
                guard resp.id == requestID else { continue }
                let latency = max(0, nowMs() - startedMs)
                if let err = resp.error {
                    if cancelRequested {
                        return TurnResult(stopReason: .cancelled, usage: usage, latencyMs: latency, toolCalls: toolCalls)
                    }
                    throw BackendError.stream("ACP session/prompt error \(err.code): \(err.message)")
                }
                let result = resp.result ?? .object([:])
                if let resultUsage = Self.parseUsage(result["usage"]), resultUsage != .zero {
                    usage = resultUsage
                    await onEvent(.usage(resultUsage))
                }
                let stopReason: StopReason
                if cancelRequested {
                    stopReason = .cancelled
                } else {
                    stopReason = Self.mapStopReason(result["stopReason"]?.stringValue)
                }
                return TurnResult(stopReason: stopReason, usage: usage, latencyMs: latency, toolCalls: toolCalls)
            }
        }

        let latency = max(0, nowMs() - startedMs)
        needsRespawn = true
        if cancelRequested {
            return TurnResult(stopReason: .cancelled, usage: usage, latencyMs: latency, toolCalls: toolCalls)
        }
        let tail = BackendError.scrub(child.stderrTail, key: mcpEndpoint?.token)
        let detail = tail.isEmpty ? "ACP subprocess closed stdout unexpectedly." : "ACP subprocess exited: \(tail)"
        throw BackendError.transport(detail)
    }

    public func cancelTurn() async {
        cancelRequested = true
        guard let child = process, let sid = sessionID else { return }
        let notif = JSONRPCNotification(method: "session/cancel", params: ["sessionId": .string(sid)])
        try? writeMessage(.notification(notif), to: child)
    }

    public func closeSession() async {
        let child = process
        process = nil
        sessionID = nil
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

    // MARK: - JSON-RPC Helpers

    private func allocateID() -> JSONRPCID {
        let id = JSONRPCID.int(nextRequestID)
        nextRequestID += 1
        return id
    }

    private func writeMessage(_ message: JSONRPCMessage, to child: ChildProcess) throws {
        let data = try message.encoded()
        let line = String(decoding: data, as: UTF8.self)
        guard child.writeLine(line) else {
            let tail = BackendError.scrub(child.stderrTail, key: mcpEndpoint?.token)
            throw BackendError.transport(tail.isEmpty ? "Failed to write to ACP stdin." : "Failed to write to ACP stdin: \(tail)")
        }
    }

    private func decodeJSONRPCLine(_ line: String) -> JSONRPCMessage? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{" else { return nil }
        return try? JSONRPCMessage.decode(Data(trimmed.utf8))
    }

    private func sendRPCRequest(method: String, params: JSONValue?) async throws -> JSONValue {
        guard let child = process else { throw BackendError.noSession }
        let id = allocateID()
        let req = JSONRPCRequest(id: id, method: method, params: params)
        try writeMessage(.request(req), to: child)

        while let line = await child.nextLine() {
            guard let msg = decodeJSONRPCLine(line) else { continue }
            switch msg {
            case .notification:
                continue
            case .request(let incoming):
                try handleServerRequest(incoming, on: child)
            case .response(let resp):
                guard resp.id == id else { continue }
                if let err = resp.error { throw err }
                return resp.result ?? .object([:])
            }
        }
        let tail = BackendError.scrub(child.stderrTail, key: mcpEndpoint?.token)
        throw BackendError.transport(tail.isEmpty ? "ACP subprocess exited during \(method)." : "ACP subprocess exited during \(method): \(tail)")
    }

    private func handleServerRequest(_ request: JSONRPCRequest, on child: ChildProcess) throws {
        if request.method == "session/request_permission" {
            let responsePayload = Self.evaluatePermissionRequest(request.params)
            let resp = JSONRPCResponse(id: request.id, result: responsePayload)
            try writeMessage(.response(resp), to: child)
        } else {
            let resp = JSONRPCResponse(id: request.id, error: .methodNotFound(request.method))
            try writeMessage(.response(resp), to: child)
        }
    }

    // MARK: - Update & Permission Mapping

    private func handleSessionUpdate(
        _ params: JSONValue,
        usage: inout TokenUsage,
        toolCalls: inout [ToolCall],
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async {
        let update = params["update"] ?? params
        let kind = update["sessionUpdate"]?.stringValue ?? update["type"]?.stringValue ?? ""

        switch kind {
        case "agent_message_chunk", "text":
            if let text = Self.extractText(from: update), !text.isEmpty {
                await onEvent(.textDelta(text))
            }
        case "agent_thought_chunk", "thought_chunk", "thought":
            if let text = Self.extractText(from: update), !text.isEmpty {
                await onEvent(.thinkingDelta(text))
            }
        case "tool_call":
            let callID = update["toolCallId"]?.stringValue ?? update["id"]?.stringValue ?? UUID().uuidString
            let name = update["name"]?.stringValue ?? update["toolName"]?.stringValue ?? update["title"]?.stringValue ?? "tool"
            let rawInput = update["rawInput"] ?? update["arguments"] ?? update["input"] ?? .object([:])
            let argsJSON = (try? rawInput.jsonString()) ?? "{}"
            let call = ToolCall(id: callID, name: name, argumentsJSON: argsJSON)
            toolCalls.append(call)
            await onEvent(.toolCall(id: callID, name: name, argumentsJSON: argsJSON))
        case "tool_call_update":
            let title = update["title"]?.stringValue ?? update["name"]?.stringValue ?? update["toolCallId"]?.stringValue ?? "tool"
            let status = update["status"]?.stringValue ?? "updated"
            await onEvent(.status("\(title): \(status)"))
        case "usage", "usage_update":
            if let u = Self.parseUsage(update["usage"] ?? update) {
                usage = u
                await onEvent(.usage(u))
            }
        default:
            if let u = Self.parseUsage(update["usage"] ?? params["usage"]) {
                usage = u
                await onEvent(.usage(u))
            }
        }
    }

    static func evaluatePermissionRequest(_ params: JSONValue?) -> JSONValue {
        let approved = isAllowedDesktopTool(params)
        let options = params?["options"]?.arrayValue ?? []

        if approved {
            let allowID = findOptionID(in: options, kinds: ["allow_once", "allow_always"]) ?? "allow_once"
            return ["outcome": ["outcome": "selected", "optionId": .string(allowID)]]
        } else {
            if let rejectID = findOptionID(in: options, kinds: ["reject_once", "reject_always"]) {
                return ["outcome": ["outcome": "selected", "optionId": .string(rejectID)]]
            }
            return ["outcome": ["outcome": "cancelled"]]
        }
    }

    private static let allowedDesktopToolNames: Set<String> = {
        var names = Set<String>()
        for tool in DesktopToolRegistry.toolNames {
            let lower = tool.lowercased()
            names.insert(lower)
            names.insert("mcp__freefall__\(lower)")
            names.insert("mcp__freefall-desktop__\(lower)")
        }
        return names
    }()

    static func isAllowedDesktopTool(_ params: JSONValue?) -> Bool {
        guard let params else { return false }
        let toolCall = params["toolCall"]

        let serverCandidates = [
            params["serverName"]?.stringValue,
            params["mcpServer"]?.stringValue,
            params["server"]?.stringValue,
            toolCall?["serverName"]?.stringValue,
            toolCall?["mcpServer"]?.stringValue,
            toolCall?["server"]?.stringValue,
        ].compactMap { $0?.lowercased() }

        for server in serverCandidates {
            if server == "freefall-desktop" || server == "freefall" {
                return true
            }
        }

        let nameCandidates = [
            params["toolName"]?.stringValue,
            params["name"]?.stringValue,
            params["title"]?.stringValue,
            toolCall?["toolName"]?.stringValue,
            toolCall?["name"]?.stringValue,
            toolCall?["title"]?.stringValue,
        ].compactMap { $0 }

        for raw in nameCandidates {
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if allowedDesktopToolNames.contains(lower) {
                return true
            }
        }
        return false
    }

    private static func findOptionID(in options: [JSONValue], kinds: [String]) -> String? {
        for kind in kinds {
            for option in options {
                if option["kind"]?.stringValue == kind,
                   let id = option["optionId"]?.stringValue ?? option["id"]?.stringValue {
                    return id
                }
            }
        }
        return nil
    }

    private static func configOptionsIncludeModel(_ value: JSONValue?) -> Bool {
        guard let arr = value?.arrayValue else { return false }
        return arr.contains { item in
            item["id"]?.stringValue == "model" || item["configId"]?.stringValue == "model"
        }
    }

    private static func extractText(from update: JSONValue) -> String? {
        if let t = update["content"]?["text"]?.stringValue { return t }
        if let t = update["text"]?.stringValue { return t }
        if let t = update["delta"]?.stringValue { return t }
        return nil
    }

    private static func parseUsage(_ value: JSONValue?) -> TokenUsage? {
        guard let obj = value?.objectValue else { return nil }
        let input = intValue(obj["inputTokens"] ?? obj["input_tokens"] ?? obj["input"]) ?? 0
        let output = intValue(obj["outputTokens"] ?? obj["output_tokens"] ?? obj["output"]) ?? 0
        let cached = intValue(obj["cachedInputTokens"] ?? obj["cached_input_tokens"] ?? obj["cache_read_input_tokens"] ?? obj["cachedInput"]) ?? 0
        if input == 0 && output == 0 && cached == 0 { return nil }
        return TokenUsage(input: input, output: output, cachedInput: cached)
    }

    private static func intValue(_ v: JSONValue?) -> Int? {
        guard let d = v?.doubleValue else { return nil }
        return Int(d)
    }

    private static func mapStopReason(_ raw: String?) -> StopReason {
        switch raw {
        case nil, "end_turn": return .endTurn
        case "tool_use": return .toolUse
        case "max_tokens": return .maxTokens
        case "cancelled", "canceled": return .cancelled
        case "error": return .error
        default: return .other
        }
    }

    private static func writeEphemeralFrame(_ data: Data) throws -> String {
        let path = "/tmp/freefall-frame-\(UUID().uuidString).jpg"
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw BackendError.transport("Failed to create ephemeral frame file (errno \(errno)).")
        }
        var committed = false
        defer {
            if !committed { unlink(path) }
        }
        guard fchmod(fd, 0o600) == 0 else {
            close(fd)
            throw BackendError.transport("Failed to set permissions on ephemeral frame file (errno \(errno)).")
        }
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress, raw.count > 0 else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
        guard ok, close(fd) == 0 else {
            _ = close(fd)
            throw BackendError.transport("Failed to write ephemeral frame file (errno \(errno)).")
        }
        committed = true
        return path
    }
}

/// Thread-safe text accumulator for a turn's streamed reply (captured by a `@Sendable` event wrapper).
private final class ReplyAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""

    func append(_ text: String) {
        lock.lock(); buffer += text; lock.unlock()
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }
}
