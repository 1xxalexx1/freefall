import Foundation
import Security

// Minimal HTTP/1.1 pieces used by LocalMCPHTTPServer. Internal; exercised via @testable in tests.

struct HTTPRequest: Sendable, Equatable {
    var method: String
    var target: String
    var version: String
    /// Header names lowercased. First occurrence wins.
    var headers: [String: String]
    var body: Data

    var path: String { target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target }

    var wantsClose: Bool {
        let conn = headers["connection"]?.lowercased() ?? ""
        if conn.contains("close") { return true }
        return version == "HTTP/1.0" && !conn.contains("keep-alive")
    }
}

struct HTTPRejection: Sendable, Equatable {
    var status: Int
    var reason: String
}

enum HTTPParseOutcome: Sendable, Equatable {
    case incomplete
    case complete(HTTPRequest, consumed: Int)
    case rejected(HTTPRejection)
}

enum HTTPRequestParser {
    static let maxHeaderBytes = 16 * 1024
    private static let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    static func parse(_ buffer: Data, maxBodyBytes: Int) -> HTTPParseOutcome {
        guard let end = buffer.range(of: terminator) else {
            return buffer.count > maxHeaderBytes ? .rejected(.init(status: 431, reason: "Request header too large")) : .incomplete
        }
        let headerLength = buffer.distance(from: buffer.startIndex, to: end.lowerBound)
        if headerLength > maxHeaderBytes { return .rejected(.init(status: 431, reason: "Request header too large")) }

        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let startParts = lines[0].split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard startParts.count == 3 else { return .rejected(.init(status: 400, reason: "Malformed request line")) }
        let version = startParts[2]
        guard version.hasPrefix("HTTP/1.") else { return .rejected(.init(status: 505, reason: "HTTP version not supported")) }

        var headers: [String: String] = [:]
        var contentLengths: [String] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .rejected(.init(status: 400, reason: "Malformed header")) }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return .rejected(.init(status: 400, reason: "Malformed header")) }
            if name == "content-length" { contentLengths.append(value) }
            if headers[name] == nil { headers[name] = value }
        }

        if headers["transfer-encoding"] != nil {
            return .rejected(.init(status: 501, reason: "Transfer-Encoding is not supported; send Content-Length"))
        }
        var bodyLength = 0
        if let first = contentLengths.first {
            let isDigits = !first.isEmpty && first.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
            guard contentLengths.allSatisfy({ $0 == first }), isDigits else {
                return .rejected(.init(status: 400, reason: "Invalid Content-Length"))
            }
            // A digit string too long for Int is absurdly large, not malformed.
            bodyLength = Int(first) ?? Int.max
        }
        if bodyLength > maxBodyBytes { return .rejected(.init(status: 413, reason: "Request body too large")) }

        let bodyStart = end.upperBound
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= bodyLength else { return .incomplete }
        let bodyEnd = buffer.index(bodyStart, offsetBy: bodyLength)
        let consumed = buffer.distance(from: buffer.startIndex, to: bodyEnd)
        let request = HTTPRequest(method: startParts[0], target: startParts[1], version: version,
                                  headers: headers, body: Data(buffer[bodyStart..<bodyEnd]))
        return .complete(request, consumed: consumed)
    }
}

struct HTTPResponse: Sendable, Equatable {
    var status: Int
    var headers: [(String, String)] = []
    var body: Data = Data()
    var close = false

    static func == (l: HTTPResponse, r: HTTPResponse) -> Bool {
        l.status == r.status && l.body == r.body && l.close == r.close
            && l.headers.map { "\($0.0):\($0.1)" } == r.headers.map { "\($0.0):\($0.1)" }
    }

    static func json(_ body: Data, status: Int = 200, close: Bool = false) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "application/json")], body: body, close: close)
    }

    static func empty(_ status: Int, headers: [(String, String)] = [], close: Bool = false) -> HTTPResponse {
        HTTPResponse(status: status, headers: headers, body: Data(), close: close)
    }

    static func text(_ status: Int, _ message: String, headers: [(String, String)] = [], close: Bool = false) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")] + headers,
                     body: Data(message.utf8), close: close)
    }

    static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        case 431: "Request Header Fields Too Large"
        case 501: "Not Implemented"
        case 505: "HTTP Version Not Supported"
        default: "Status"
        }
    }

    func serialized() -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(body.count)\r\n"
        head += close ? "Connection: close\r\n" : "Connection: keep-alive\r\n"
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }
}

enum MCPSecurity {
    /// 32 random bytes from SecRandomCopyBytes as 64 lowercase hex chars.
    static func makeToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Length-independent-time comparison over UTF-8 bytes.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff: UInt64 = UInt64(bitPattern: Int64(x.count ^ y.count))
        for i in 0..<max(x.count, y.count) {
            let xb: UInt64 = i < x.count ? UInt64(x[i]) : 0
            let yb: UInt64 = i < y.count ? UInt64(y[i]) : 0
            diff |= xb ^ yb
        }
        return diff == 0
    }

    static func bearerToken(from authorization: String?) -> String? {
        guard let authorization else { return nil }
        let parts = authorization.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    private static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    private static func isValidPort(_ s: Substring) -> Bool {
        guard !s.isEmpty, s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let port = Int(s), (1...65535).contains(port) else {
            return false
        }
        return true
    }

    /// `Host` header value (may include a numeric port) is loopback.
    static func isLoopbackHostHeader(_ value: String) -> Bool {
        let lower = value.lowercased()
        if lower.hasPrefix("[") {
            guard let close = lower.firstIndex(of: "]") else { return false }
            let host = String(lower[lower.startIndex...close])
            guard host == "[::1]" else { return false }
            let after = lower.index(after: close)
            if after == lower.endIndex { return true }
            guard lower[after] == ":" else { return false }
            return isValidPort(lower[lower.index(after: after)...])
        }
        if let colon = lower.firstIndex(of: ":") {
            if lower == "::1" { return true }
            guard lower.lastIndex(of: ":") == colon else { return false }
            let host = String(lower[lower.startIndex..<colon])
            let portPart = lower[lower.index(after: colon)...]
            guard (host == "127.0.0.1" || host == "localhost"), isValidPort(portPart) else { return false }
            return true
        }
        return lower == "127.0.0.1" || lower == "localhost"
    }

    /// `Origin` header value (scheme://host[:port]) is loopback. "null" and anything unparsable are not.
    static func isLoopbackOrigin(_ value: String) -> Bool {
        guard let host = URL(string: value)?.host?.lowercased() else { return false }
        return loopbackHosts.contains(host)
    }
}
