import Foundation
import FreefallCore

struct GeminiCodec: ProviderCodec {
    static let defaultBaseURL = URL(string: "https://generativelanguage.googleapis.com")!
    var baseURL: URL
    var maxTokens: Int

    func makeRequest(_ ctx: RequestContext) throws -> URLRequest {
        var model = ctx.model
        if model.hasPrefix("models/") { model.removeFirst("models/".count) }
        var body: [String: JSONValue] = [
            "contents": .array(ctx.messages.map(Self.encode)),
            "generationConfig": ["maxOutputTokens": .number(Double(maxTokens))],
        ]
        if !ctx.systemPrompt.isEmpty {
            body["systemInstruction"] = ["parts": [["text": .string(ctx.systemPrompt)]]]
        }
        if !ctx.tools.isEmpty {
            body["tools"] = [["functionDeclarations": .array(ctx.tools.map(Self.declaration))]]
        }
        var comps = URLComponents(url: Wire.endpoint(baseURL, "v1beta/models/\(model):streamGenerateContent"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "alt", value: "sse")]   // the key goes in a header, never the URL
        var headers: [String: String] = [:]
        if let key = ctx.apiKey { headers["x-goog-api-key"] = key }
        return try Wire.request(comps.url!, headers: headers, body: .object(body))
    }

    static func declaration(_ t: ToolDefinition) -> JSONValue {
        var d: [String: JSONValue] = ["name": .string(t.name), "description": .string(t.description)]
        let schema = sanitize(.object(t.inputSchema))
        // Gemini rejects an OBJECT schema with no properties; omit parameters instead.
        let emptyObject = schema["type"]?.stringValue == "object" && (schema["properties"]?.objectValue ?? [:]).isEmpty
        if !emptyObject { d["parameters"] = schema }
        return .object(d)
    }

    /// Gemini accepts an OpenAPI subset of JSON Schema.
    static func sanitize(_ v: JSONValue) -> JSONValue {
        let unsupported: Set<String> = ["additionalProperties", "$schema", "exclusiveMinimum", "exclusiveMaximum"]
        switch v {
        case .object(let o):
            var out: [String: JSONValue] = [:]
            for (k, val) in o where !unsupported.contains(k) { out[k] = sanitize(val) }
            return .object(out)
        case .array(let a): return .array(a.map(sanitize))
        default: return v
        }
    }

    static func encode(_ m: HistoryMessage) -> JSONValue {
        switch m {
        case .user(let u):
            var parts: [JSONValue] = []
            for r in u.toolResults {
                let key = r.isError ? "error" : "output"
                parts.append(["functionResponse": ["name": .string(r.name), "response": [key: .string(r.content)]]])
            }
            if let img = u.image {
                parts.append(["inlineData": ["mimeType": .string(img.mimeType), "data": .string(Wire.base64(img))]])
            }
            if !u.text.isEmpty { parts.append(["text": .string(u.text)]) }
            return ["role": "user", "parts": .array(parts)]
        case .assistant(let a):
            var parts: [JSONValue] = []
            if !a.text.isEmpty { parts.append(["text": .string(a.text)]) }
            for c in a.toolCalls {
                var p: [String: JSONValue] = ["functionCall": ["name": .string(c.name),
                                                               "args": Wire.argumentsObject(c.argumentsJSON)]]
                if let sig = a.signatures[c.id] { p["thoughtSignature"] = .string(sig) }
                parts.append(.object(p))
            }
            return ["role": "model", "parts": .array(parts)]
        }
    }

    func makeDecoder(idPrefix: String) -> any StreamDecoder { GeminiDecoder(idPrefix: idPrefix) }
}

struct GeminiDecoder: StreamDecoder {
    let idPrefix: String
    private var text = ""
    private var toolCalls: [ToolCall] = []
    private var signatures: [String: String] = [:]
    private var usage = TokenUsage.zero
    private var finishReason: String?

    init(idPrefix: String) { self.idPrefix = idPrefix }

    mutating func handle(_ event: SSEEvent, emit: (AgentEvent) -> Void) throws {
        let v: JSONValue
        do { v = try JSONValue.parse(event.data) } catch { throw BackendError.stream("invalid JSON in stream event") }
        if let err = v["error"] { throw BackendError.stream(Wire.errorMessage(err)) }
        if let u = v["usageMetadata"] {
            let prompt = Wire.int(u["promptTokenCount"]) ?? 0
            let cached = Wire.int(u["cachedContentTokenCount"]) ?? 0
            let out = (Wire.int(u["candidatesTokenCount"]) ?? 0) + (Wire.int(u["thoughtsTokenCount"]) ?? 0)
            usage = TokenUsage(input: max(0, prompt - cached), output: out, cachedInput: cached)
        }
        guard let cand = v["candidates"]?.arrayValue?.first else { return }
        for part in cand["content"]?["parts"]?.arrayValue ?? [] {
            if let fc = part["functionCall"], let name = fc["name"]?.stringValue {
                let id = fc["id"]?.stringValue ?? "\(idPrefix)_call_\(toolCalls.count)"
                let args = (fc["args"].flatMap { try? $0.jsonString() }) ?? "{}"
                let call = ToolCall(id: id, name: name, argumentsJSON: args)
                toolCalls.append(call)
                if let sig = part["thoughtSignature"]?.stringValue { signatures[id] = sig }
                emit(.toolCall(id: id, name: name, argumentsJSON: args))
            } else if let t = part["text"]?.stringValue, !t.isEmpty {
                if part["thought"]?.boolValue == true {
                    emit(.thinkingDelta(t))
                } else {
                    text += t
                    emit(.textDelta(t))
                }
            }
        }
        if let f = cand["finishReason"]?.stringValue { finishReason = f }
    }

    mutating func sawDone() {}

    mutating func finish(emit: (AgentEvent) -> Void) throws -> StreamOutcome {
        guard finishReason != nil || !toolCalls.isEmpty || !text.isEmpty else {
            throw BackendError.stream("stream ended without a response")
        }
        let stop: StopReason
        if !toolCalls.isEmpty { stop = .toolUse }
        else if finishReason == "MAX_TOKENS" { stop = .maxTokens }
        else if finishReason == "STOP" || finishReason == nil { stop = .endTurn }
        else { stop = .other }
        return StreamOutcome(stopReason: stop, usage: usage, text: text, toolCalls: toolCalls, signatures: signatures)
    }
}
