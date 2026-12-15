import Foundation
import FreefallCore

// MARK: - Identifiers

/// JSON-RPC request id: integer or string.
public enum JSONRPCID: Sendable, Hashable, Codable, CustomStringConvertible {
    case int(Int)
    case string(String)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "JSON-RPC id must be an integer or a string") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        }
    }

    public var description: String {
        switch self {
        case .int(let i): "\(i)"
        case .string(let s): s
        }
    }

    public var jsonValue: JSONValue {
        switch self {
        case .int(let i): .number(Double(i))
        case .string(let s): .string(s)
        }
    }

    public init?(jsonValue: JSONValue) {
        switch jsonValue {
        case .string(let s): self = .string(s)
        case .number(let d):
            guard d == d.rounded(), abs(d) < 9_007_199_254_740_992 else { return nil }
            self = .int(Int(d))
        default: return nil
        }
    }
}

// MARK: - Error

public struct JSONRPCError: Error, Sendable, Equatable, Codable {
    public static let parseErrorCode = -32700
    public static let invalidRequestCode = -32600
    public static let methodNotFoundCode = -32601
    public static let invalidParamsCode = -32602
    public static let internalErrorCode = -32603
    /// Implementation-defined server error range starts at -32000.
    public static let serverErrorCode = -32000

    public var code: Int
    public var message: String
    public var data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code; self.message = message; self.data = data
    }

    public static func parseError(_ message: String = "Parse error") -> JSONRPCError { .init(code: parseErrorCode, message: message) }
    public static func invalidRequest(_ message: String = "Invalid Request") -> JSONRPCError { .init(code: invalidRequestCode, message: message) }
    public static func methodNotFound(_ method: String) -> JSONRPCError { .init(code: methodNotFoundCode, message: "Method not found: \(method)") }
    public static func invalidParams(_ message: String = "Invalid params") -> JSONRPCError { .init(code: invalidParamsCode, message: message) }
    public static func internalError(_ message: String = "Internal error") -> JSONRPCError { .init(code: internalErrorCode, message: message) }
    public static func server(_ message: String) -> JSONRPCError { .init(code: serverErrorCode, message: message) }

    var jsonValue: JSONValue {
        var o: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { o["data"] = data }
        return .object(o)
    }

    init?(jsonValue: JSONValue) {
        guard case .object(let o) = jsonValue, let c = o["code"]?.doubleValue, c == c.rounded(),
              let m = o["message"]?.stringValue else { return nil }
        self.init(code: Int(c), message: m, data: o["data"])
    }
}

// MARK: - Messages

private func envelope(_ value: JSONValue) throws -> [String: JSONValue] {
    guard case .object(let o) = value else { throw JSONRPCError.invalidRequest("JSON-RPC message must be an object") }
    guard o["jsonrpc"]?.stringValue == "2.0" else { throw JSONRPCError.invalidRequest("Missing or wrong \"jsonrpc\" version (expected \"2.0\")") }
    return o
}

private func validatedParams(_ o: [String: JSONValue]) throws -> JSONValue? {
    guard let p = o["params"], p != .null else { return nil }
    switch p {
    case .object, .array: return p
    default: throw JSONRPCError.invalidRequest("\"params\" must be an object or array")
    }
}

public struct JSONRPCRequest: Sendable, Equatable, Codable {
    public var id: JSONRPCID
    public var method: String
    public var params: JSONValue?

    public init(id: JSONRPCID, method: String, params: JSONValue? = nil) {
        self.id = id; self.method = method; self.params = params
    }

    init(jsonValue: JSONValue) throws {
        let o = try envelope(jsonValue)
        guard let idv = o["id"], let id = JSONRPCID(jsonValue: idv) else { throw JSONRPCError.invalidRequest("Invalid request id") }
        guard let method = o["method"]?.stringValue else { throw JSONRPCError.invalidRequest("\"method\" must be a string") }
        self.init(id: id, method: method, params: try validatedParams(o))
    }

    var jsonValue: JSONValue {
        var o: [String: JSONValue] = ["jsonrpc": "2.0", "id": id.jsonValue, "method": .string(method)]
        if let params { o["params"] = params }
        return .object(o)
    }

    public init(from decoder: Decoder) throws {
        do { try self.init(jsonValue: try JSONValue(from: decoder)) }
        catch let e as JSONRPCError { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: e.message)) }
    }
    public func encode(to encoder: Encoder) throws { try jsonValue.encode(to: encoder) }
}

public struct JSONRPCNotification: Sendable, Equatable, Codable {
    public var method: String
    public var params: JSONValue?

    public init(method: String, params: JSONValue? = nil) { self.method = method; self.params = params }

    init(jsonValue: JSONValue) throws {
        let o = try envelope(jsonValue)
        guard let method = o["method"]?.stringValue else { throw JSONRPCError.invalidRequest("\"method\" must be a string") }
        self.init(method: method, params: try validatedParams(o))
    }

    var jsonValue: JSONValue {
        var o: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if let params { o["params"] = params }
        return .object(o)
    }

    public init(from decoder: Decoder) throws {
        do { try self.init(jsonValue: try JSONValue(from: decoder)) }
        catch let e as JSONRPCError { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: e.message)) }
    }
    public func encode(to encoder: Encoder) throws { try jsonValue.encode(to: encoder) }
}

public struct JSONRPCResponse: Sendable, Equatable, Codable {
    public enum Outcome: Sendable, Equatable {
        case result(JSONValue)
        case error(JSONRPCError)
    }

    /// `nil` only for error responses to requests whose id could not be determined (encoded as `null`).
    public var id: JSONRPCID?
    public var outcome: Outcome

    public init(id: JSONRPCID?, outcome: Outcome) { self.id = id; self.outcome = outcome }
    public init(id: JSONRPCID?, result: JSONValue) { self.init(id: id, outcome: .result(result)) }
    public init(id: JSONRPCID?, error: JSONRPCError) { self.init(id: id, outcome: .error(error)) }

    public var result: JSONValue? { if case .result(let r) = outcome { return r }; return nil }
    public var error: JSONRPCError? { if case .error(let e) = outcome { return e }; return nil }

    init(jsonValue: JSONValue) throws {
        let o = try envelope(jsonValue)
        let id: JSONRPCID?
        switch o["id"] {
        case nil, .some(.null): id = nil
        case .some(let v):
            guard let parsed = JSONRPCID(jsonValue: v) else { throw JSONRPCError.invalidRequest("Invalid response id") }
            id = parsed
        }
        if let errValue = o["error"], errValue != .null {
            guard let err = JSONRPCError(jsonValue: errValue) else { throw JSONRPCError.invalidRequest("Malformed error object") }
            self.init(id: id, error: err)
        } else if let result = o["result"] {
            self.init(id: id, result: result)
        } else {
            throw JSONRPCError.invalidRequest("Response has neither result nor error")
        }
    }

    var jsonValue: JSONValue {
        var o: [String: JSONValue] = ["jsonrpc": "2.0", "id": id?.jsonValue ?? .null]
        switch outcome {
        case .result(let r): o["result"] = r
        case .error(let e): o["error"] = e.jsonValue
        }
        return .object(o)
    }

    public init(from decoder: Decoder) throws {
        do { try self.init(jsonValue: try JSONValue(from: decoder)) }
        catch let e as JSONRPCError { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: e.message)) }
    }
    public func encode(to encoder: Encoder) throws { try jsonValue.encode(to: encoder) }

    /// Compact single-line UTF-8 JSON (no trailing newline).
    public func encoded() throws -> Data { Data(try jsonValue.jsonString().utf8) }
}

public enum JSONRPCMessage: Sendable, Equatable {
    case request(JSONRPCRequest)
    case notification(JSONRPCNotification)
    case response(JSONRPCResponse)

    /// Decodes one incoming message. Throws `JSONRPCError` (`parseError` / `invalidRequest`).
    /// Batches are not supported and are rejected as invalid requests.
    public static func decode(_ data: Data) throws -> JSONRPCMessage {
        let value: JSONValue
        do { value = try JSONDecoder().decode(JSONValue.self, from: data) }
        catch { throw JSONRPCError.parseError() }
        guard case .object(let o) = value else {
            if case .array = value { throw JSONRPCError.invalidRequest("Batch requests are not supported") }
            throw JSONRPCError.invalidRequest("JSON-RPC message must be an object")
        }
        if o["method"] != nil {
            return o["id"] != nil ? .request(try JSONRPCRequest(jsonValue: value))
                                  : .notification(try JSONRPCNotification(jsonValue: value))
        }
        if o["result"] != nil || o["error"] != nil { return .response(try JSONRPCResponse(jsonValue: value)) }
        throw JSONRPCError.invalidRequest("Not a request, notification or response")
    }

    public var jsonValue: JSONValue {
        switch self {
        case .request(let r): r.jsonValue
        case .notification(let n): n.jsonValue
        case .response(let r): r.jsonValue
        }
    }

    /// Compact single-line UTF-8 JSON (no trailing newline).
    public func encoded() throws -> Data { Data(try jsonValue.jsonString().utf8) }
}

// MARK: - Framing

/// Newline-delimited framing. Feed arbitrary read chunks; get back complete lines
/// (without the terminator, `\r` stripped, blank lines dropped).
public struct LineFramer: Sendable {
    private var buffer = Data()
    public init() {}

    public var pendingByteCount: Int { buffer.count }

    public mutating func push(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        var start = buffer.startIndex
        while let nl = buffer[start...].firstIndex(of: 0x0A) {
            if let line = Self.clean(buffer[start..<nl]) { lines.append(line) }
            start = buffer.index(after: nl)
        }
        if start != buffer.startIndex { buffer = Data(buffer[start...]) }
        return lines
    }

    /// Returns any unterminated trailing line (call at EOF) and clears the buffer.
    public mutating func flush() -> Data? {
        defer { buffer.removeAll() }
        return Self.clean(buffer[...])
    }

    private static func clean(_ slice: Data.SubSequence) -> Data? {
        var line = Data(slice)
        if line.last == 0x0D { line.removeLast() }
        if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { return nil }
        return line
    }

    /// `message + "\n"`.
    public static func frame(_ message: Data) -> Data {
        var d = message
        d.append(0x0A)
        return d
    }
}
