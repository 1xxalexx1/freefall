import Foundation
import FreefallCore

struct ImageAttachment: Sendable, Equatable {
    var data: Data
    var mimeType: String
}

struct ResolvedToolResult: Sendable, Equatable {
    var callID: String
    var name: String
    var content: String
    var isError: Bool
}

struct UserMessage: Sendable, Equatable {
    var text: String
    var image: ImageAttachment?
    var toolResults: [ResolvedToolResult]
}

struct AssistantMessage: Sendable, Equatable {
    var text: String
    var toolCalls: [ToolCall]
    /// Provider-specific opaque tokens that must be echoed back (Gemini thought signatures), keyed by call id.
    var signatures: [String: String] = [:]
}

enum HistoryMessage: Sendable, Equatable {
    case user(UserMessage)
    case assistant(AssistantMessage)
}

struct ConversationHistory: Sendable, Equatable {
    var messages: [HistoryMessage] = []

    /// Images live only in the turn they were sent.
    mutating func dropImages() {
        for i in messages.indices {
            if case .user(var u) = messages[i], u.image != nil {
                u.image = nil
                messages[i] = .user(u)
            }
        }
    }

    /// Tool calls from the trailing assistant message that still await results.
    var pendingToolCalls: [ToolCall] {
        if case .assistant(let a)? = messages.last { return a.toolCalls }
        return []
    }

    /// Validates tool-result pairing and appends the user message.
    /// Unknown call ids throw; calls left without a result get a synthetic error result so the
    /// provider never sees an orphaned tool_use.
    mutating func appendUser(_ turn: TurnInput) throws {
        let pending = pendingToolCalls
        var byID: [String: ToolResult] = [:]
        for r in turn.toolResults {
            guard pending.contains(where: { $0.id == r.toolCallID }) else {
                throw BackendError.invalidRequest("tool result for unknown call id '\(r.toolCallID)'")
            }
            if byID[r.toolCallID] == nil { byID[r.toolCallID] = r }
        }
        let resolved = pending.map { call -> ResolvedToolResult in
            if let r = byID[call.id] {
                return ResolvedToolResult(callID: call.id, name: call.name, content: r.content, isError: r.isError)
            }
            return ResolvedToolResult(callID: call.id, name: call.name,
                                      content: "No result was returned for this tool call.", isError: true)
        }
        var image: ImageAttachment?
        if let data = turn.imageData {
            image = ImageAttachment(data: data, mimeType: turn.imageMimeType ?? "image/jpeg")
        }
        if turn.text.isEmpty && image == nil && resolved.isEmpty {
            throw BackendError.invalidRequest("empty turn")
        }
        dropImages()
        messages.append(.user(UserMessage(text: turn.text, image: image, toolResults: resolved)))
    }
}

/// Everything a codec needs to build one request.
struct RequestContext: Sendable {
    var model: String
    var systemPrompt: String
    var tools: [ToolDefinition]
    var messages: [HistoryMessage]
    var apiKey: String?
}

/// What a finished stream produced.
struct StreamOutcome: Sendable {
    var stopReason: StopReason
    var usage: TokenUsage
    var text: String
    var toolCalls: [ToolCall]
    var signatures: [String: String] = [:]
}

protocol StreamDecoder: Sendable {
    mutating func handle(_ event: SSEEvent, emit: (AgentEvent) -> Void) throws
    /// Called when the `[DONE]` sentinel arrives.
    mutating func sawDone()
    mutating func finish(emit: (AgentEvent) -> Void) throws -> StreamOutcome
}

protocol ProviderCodec: Sendable {
    func makeRequest(_ ctx: RequestContext) throws -> URLRequest
    func makeDecoder(idPrefix: String) -> any StreamDecoder
}

enum Wire {
    static func data(_ v: JSONValue) throws -> Data { Data(try v.jsonString().utf8) }

    static func int(_ v: JSONValue?) -> Int? {
        guard let d = v?.doubleValue, d.isFinite else { return nil }
        return Int(d)
    }

    /// Arguments JSON as an object; models occasionally emit invalid/truncated JSON, which becomes `{}`.
    static func argumentsObject(_ json: String) -> JSONValue {
        let t = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .object([:]) }
        if let v = try? JSONValue.parse(t), v.objectValue != nil { return v }
        return .object([:])
    }

    static func endpoint(_ base: URL, _ path: String) -> URL {
        var s = base.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        var p = path
        if s.hasSuffix("/v1") && p.hasPrefix("v1/") { p.removeFirst(3) }
        if s.hasSuffix("/v1beta") && p.hasPrefix("v1beta/") { p.removeFirst(6) }
        return URL(string: s + (p.hasPrefix("/") ? p : "/" + p)) ?? base
    }

    static func base64(_ img: ImageAttachment) -> String { img.data.base64EncodedString() }

    static func request(_ url: URL, headers: [String: String], body: JSONValue) throws -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.timeoutInterval = 120
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = try data(body)
        return r
    }

    static func errorMessage(_ v: JSONValue?) -> String {
        guard let v else { return "unknown error" }
        if let s = v.stringValue { return s }
        let kind = v["type"]?.stringValue ?? v["status"]?.stringValue ?? v["code"]?.stringValue
        let msg = v["message"]?.stringValue
        switch (kind, msg) {
        case let (k?, m?): return "\(k): \(m)"
        case let (nil, m?): return m
        case let (k?, nil): return k
        default: return (try? v.jsonString()) ?? "unknown error"
        }
    }
}
