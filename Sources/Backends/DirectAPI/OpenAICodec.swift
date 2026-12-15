import Foundation
import FreefallCore

/// OpenAI Chat Completions wire format; also served by OpenRouter, Groq, Fireworks, Ollama,
/// LM Studio, mlx_vlm.server, llama-server and vLLM.
struct OpenAICodec: ProviderCodec {
    var baseURL: URL
    var maxTokens: Int

    func makeRequest(_ ctx: RequestContext) throws -> URLRequest {
        var messages: [JSONValue] = []
        if !ctx.systemPrompt.isEmpty { messages.append(["role": "system", "content": .string(ctx.systemPrompt)]) }
        for m in ctx.messages { messages.append(contentsOf: Self.encode(m)) }
        var body: [String: JSONValue] = [
            "model": .string(ctx.model),
            "stream": true,
            "stream_options": ["include_usage": true],
            "max_tokens": .number(Double(maxTokens)),
            "messages": .array(messages),
        ]
        if !ctx.tools.isEmpty {
            body["tools"] = .array(ctx.tools.map {
                ["type": "function",
                 "function": ["name": .string($0.name), "description": .string($0.description),
                              "parameters": .object($0.inputSchema)]]
            })
        }
        var headers: [String: String] = [:]
        if let key = ctx.apiKey { headers["Authorization"] = "Bearer \(key)" }
        return try Wire.request(Wire.endpoint(baseURL, "chat/completions"), headers: headers, body: .object(body))
    }

    static func encode(_ m: HistoryMessage) -> [JSONValue] {
        switch m {
        case .user(let u):
            var out: [JSONValue] = []
            // Tool messages must directly follow the assistant message that made the calls.
            for r in u.toolResults {
                out.append(["role": "tool", "tool_call_id": .string(r.callID),
                            "content": .string(r.isError ? "Error: \(r.content)" : r.content)])
            }
            if u.image != nil || !u.text.isEmpty {
                if let img = u.image {
                    var parts: [JSONValue] = []
                    if !u.text.isEmpty { parts.append(["type": "text", "text": .string(u.text)]) }
                    parts.append(["type": "image_url",
                                  "image_url": ["url": .string("data:\(img.mimeType);base64,\(Wire.base64(img))")]])
                    out.append(["role": "user", "content": .array(parts)])
                } else {
                    out.append(["role": "user", "content": .string(u.text)])
                }
            }
            return out
        case .assistant(let a):
            var msg: [String: JSONValue] = ["role": "assistant",
                                            "content": a.text.isEmpty ? .null : .string(a.text)]
            if !a.toolCalls.isEmpty {
                msg["tool_calls"] = .array(a.toolCalls.map {
                    ["id": .string($0.id), "type": "function",
                     "function": ["name": .string($0.name),
                                  "arguments": .string($0.argumentsJSON.isEmpty ? "{}" : $0.argumentsJSON)]]
                })
            }
            return [.object(msg)]
        }
    }

    func makeDecoder(idPrefix: String) -> any StreamDecoder { OpenAIDecoder(idPrefix: idPrefix) }
}

struct OpenAIDecoder: StreamDecoder {
    private struct Pending { var id = ""; var name = ""; var args = "" }
    let idPrefix: String
    private var pending: [Int: Pending] = [:]
    private var text = ""
    private var usage = TokenUsage.zero
    private var finish: String?
    private var done = false

    init(idPrefix: String) { self.idPrefix = idPrefix }

    mutating func handle(_ event: SSEEvent, emit: (AgentEvent) -> Void) throws {
        let v: JSONValue
        do { v = try JSONValue.parse(event.data) } catch { throw BackendError.stream("invalid JSON in stream event") }
        if let err = v["error"] { throw BackendError.stream(Wire.errorMessage(err)) }
        if let u = v["usage"], u.objectValue != nil {
            let prompt = Wire.int(u["prompt_tokens"]) ?? 0
            let cached = Wire.int(u["prompt_tokens_details"]?["cached_tokens"]) ?? 0
            usage = TokenUsage(input: max(0, prompt - cached), output: Wire.int(u["completion_tokens"]) ?? 0, cachedInput: cached)
        }
        guard let choice = v["choices"]?.arrayValue?.first else { return }
        if let d = choice["delta"] {
            if let t = d["content"]?.stringValue, !t.isEmpty { text += t; emit(.textDelta(t)) }
            if let t = (d["reasoning_content"] ?? d["reasoning"])?.stringValue, !t.isEmpty { emit(.thinkingDelta(t)) }
            for tc in d["tool_calls"]?.arrayValue ?? [] {
                let idx = Wire.int(tc["index"]) ?? 0
                var p = pending[idx] ?? Pending()
                if let id = tc["id"]?.stringValue, !id.isEmpty, p.id.isEmpty { p.id = id }
                if let n = tc["function"]?["name"]?.stringValue, !n.isEmpty, p.name.isEmpty { p.name = n }
                if let a = tc["function"]?["arguments"]?.stringValue { p.args += a }
                pending[idx] = p
            }
        }
        if let f = choice["finish_reason"]?.stringValue { finish = f }
    }

    mutating func sawDone() { done = true }

    mutating func finish(emit: (AgentEvent) -> Void) throws -> StreamOutcome {
        guard finish != nil || done else { throw BackendError.stream("stream ended before completion") }
        var calls: [ToolCall] = []
        for idx in pending.keys.sorted() {
            guard let p = pending[idx], !p.name.isEmpty else { continue }
            let args = p.args.trimmingCharacters(in: .whitespacesAndNewlines)
            let call = ToolCall(id: p.id.isEmpty ? "\(idPrefix)_call_\(idx)" : p.id, name: p.name,
                                argumentsJSON: args.isEmpty ? "{}" : args)
            calls.append(call)
            emit(.toolCall(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON))
        }
        let stop: StopReason
        switch finish {
        case "length": stop = .maxTokens
        case "tool_calls", "function_call": stop = .toolUse
        case "stop", nil: stop = calls.isEmpty ? .endTurn : .toolUse   // Ollama reports "stop" with tool calls
        default: stop = calls.isEmpty ? .other : .toolUse
        }
        return StreamOutcome(stopReason: stop, usage: usage, text: text, toolCalls: calls)
    }
}
