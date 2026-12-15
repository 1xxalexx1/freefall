import Foundation
import FreefallCore

struct AnthropicCodec: ProviderCodec {
    static let defaultBaseURL = URL(string: "https://api.anthropic.com")!
    static let version = "2023-06-01"
    var baseURL: URL
    var maxTokens: Int

    func makeRequest(_ ctx: RequestContext) throws -> URLRequest {
        var body: [String: JSONValue] = [
            "model": .string(ctx.model),
            "max_tokens": .number(Double(maxTokens)),
            "stream": true,
            "messages": .array(ctx.messages.map(Self.encode)),
        ]
        if !ctx.systemPrompt.isEmpty {
            // The breakpoint caches tools + system, which are identical every turn.
            body["system"] = [["type": "text", "text": .string(ctx.systemPrompt),
                               "cache_control": ["type": "ephemeral"]]]
        }
        if !ctx.tools.isEmpty {
            body["tools"] = .array(ctx.tools.map {
                ["name": .string($0.name), "description": .string($0.description),
                 "input_schema": .object($0.inputSchema)]
            })
        }
        var headers = ["anthropic-version": Self.version]
        if let key = ctx.apiKey { headers["x-api-key"] = key }
        return try Wire.request(Wire.endpoint(baseURL, "v1/messages"), headers: headers, body: .object(body))
    }

    static func encode(_ m: HistoryMessage) -> JSONValue {
        switch m {
        case .user(let u):
            var blocks: [JSONValue] = []
            for r in u.toolResults {
                var b: [String: JSONValue] = ["type": "tool_result", "tool_use_id": .string(r.callID),
                                              "content": .string(r.content)]
                if r.isError { b["is_error"] = true }
                blocks.append(.object(b))
            }
            if let img = u.image {
                blocks.append(["type": "image",
                               "source": ["type": "base64", "media_type": .string(img.mimeType),
                                          "data": .string(Wire.base64(img))]])
            }
            if !u.text.isEmpty { blocks.append(["type": "text", "text": .string(u.text)]) }
            return ["role": "user", "content": .array(blocks)]
        case .assistant(let a):
            var blocks: [JSONValue] = []
            if !a.text.isEmpty { blocks.append(["type": "text", "text": .string(a.text)]) }
            for c in a.toolCalls {
                blocks.append(["type": "tool_use", "id": .string(c.id), "name": .string(c.name),
                               "input": Wire.argumentsObject(c.argumentsJSON)])
            }
            return ["role": "assistant", "content": .array(blocks)]
        }
    }

    func makeDecoder(idPrefix: String) -> any StreamDecoder { AnthropicDecoder() }
}

struct AnthropicDecoder: StreamDecoder {
    private struct Block { var isToolUse: Bool; var id = ""; var name = ""; var json = "" }
    private var blocks: [Int: Block] = [:]
    private var text = ""
    private var toolCalls: [ToolCall] = []
    private var input = 0, output = 0, cacheRead = 0, cacheCreate = 0
    private var stop: StopReason?
    private var sawStop = false

    mutating func handle(_ event: SSEEvent, emit: (AgentEvent) -> Void) throws {
        let v: JSONValue
        do { v = try JSONValue.parse(event.data) } catch { throw BackendError.stream("invalid JSON in stream event") }
        let type = v["type"]?.stringValue ?? event.event ?? ""
        switch type {
        case "message_start":
            readUsage(v["message"]?["usage"])
        case "content_block_start":
            guard let i = Wire.int(v["index"]), let b = v["content_block"] else { return }
            if b["type"]?.stringValue == "tool_use" {
                blocks[i] = Block(isToolUse: true, id: b["id"]?.stringValue ?? "", name: b["name"]?.stringValue ?? "")
            } else {
                blocks[i] = Block(isToolUse: false)
            }
        case "content_block_delta":
            guard let d = v["delta"] else { return }
            switch d["type"]?.stringValue {
            case "text_delta":
                if let t = d["text"]?.stringValue, !t.isEmpty { text += t; emit(.textDelta(t)) }
            case "thinking_delta":
                if let t = d["thinking"]?.stringValue, !t.isEmpty { emit(.thinkingDelta(t)) }
            case "input_json_delta":
                if let i = Wire.int(v["index"]), let p = d["partial_json"]?.stringValue { blocks[i]?.json += p }
            default: break
            }
        case "content_block_stop":
            guard let i = Wire.int(v["index"]), let b = blocks.removeValue(forKey: i), b.isToolUse else { return }
            let json = b.json.trimmingCharacters(in: .whitespacesAndNewlines)
            let call = ToolCall(id: b.id, name: b.name, argumentsJSON: json.isEmpty ? "{}" : json)
            toolCalls.append(call)
            emit(.toolCall(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON))
        case "message_delta":
            readUsage(v["usage"])
            if let r = v["delta"]?["stop_reason"]?.stringValue { stop = Self.map(r) }
        case "message_stop":
            sawStop = true
        case "error":
            throw BackendError.stream(Wire.errorMessage(v["error"]))
        default: break   // ping and future event types
        }
    }

    private mutating func readUsage(_ u: JSONValue?) {
        guard let u else { return }
        if let n = Wire.int(u["input_tokens"]) { input = n }
        if let n = Wire.int(u["output_tokens"]) { output = n }
        if let n = Wire.int(u["cache_read_input_tokens"]) { cacheRead = n }
        if let n = Wire.int(u["cache_creation_input_tokens"]) { cacheCreate = n }
    }

    static func map(_ r: String) -> StopReason {
        switch r {
        case "end_turn", "stop_sequence": return .endTurn
        case "tool_use": return .toolUse
        case "max_tokens": return .maxTokens
        default: return .other
        }
    }

    mutating func sawDone() {}

    mutating func finish(emit: (AgentEvent) -> Void) throws -> StreamOutcome {
        guard sawStop || stop != nil else { throw BackendError.stream("stream ended before message_stop") }
        // Cache writes are billed as input; cache reads are reported separately.
        let usage = TokenUsage(input: input + cacheCreate, output: output, cachedInput: cacheRead)
        return StreamOutcome(stopReason: stop ?? .endTurn, usage: usage, text: text, toolCalls: toolCalls)
    }
}
