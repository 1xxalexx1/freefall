import Darwin
import Foundation
import Synchronization
import XCTest
@testable import MCP
import FreefallCore

/// Records every call and answers deterministically. observe returns text plus an image.
final class RecordingExecutor: DesktopToolExecuting, Sendable {
    private let recorded = Mutex<[DesktopToolCall]>([])
    private let delayNanos: UInt64
    init(delayNanos: UInt64 = 0) { self.delayNanos = delayNanos }

    var calls: [DesktopToolCall] { recorded.withLock { $0 } }

    func executeTool(_ call: DesktopToolCall) async -> DesktopToolOutput {
        recorded.withLock { $0.append(call) }
        if delayNanos > 0 { try? await Task.sleep(nanoseconds: delayNanos) }
        switch call {
        case .observe:
            return DesktopToolOutput(content: [.text("active app: Finder"), .jpeg(base64: "/9j/AAAA")])
        case .actBatch(let b):
            return .text("completed \(b.steps.count)/\(b.steps.count)")
        case .annotate(let a): return .text("annotated \(a.items.count)")
        case .clearAnnotations: return .text("cleared")
        case .requestConfirmation(let c): return .text("confirmed: \(c.summary)")
        case .say(let s): return .text("said: \(s.message)")
        case .done(let d): return .text("done: \(d.summary)")
        }
    }
}

func request(_ id: JSONRPCID, _ method: String, _ params: JSONValue? = nil) -> Data {
    try! JSONRPCMessage.request(JSONRPCRequest(id: id, method: method, params: params)).encoded()
}

func notification(_ method: String, _ params: JSONValue? = nil) -> Data {
    try! JSONRPCMessage.notification(JSONRPCNotification(method: method, params: params)).encoded()
}

func toolsCall(_ id: JSONRPCID, _ name: String, _ arguments: JSONValue? = nil) -> Data {
    var p: [String: JSONValue] = ["name": .string(name)]
    if let arguments { p["arguments"] = arguments }
    return request(id, "tools/call", .object(p))
}

func decodeResponse(_ data: Data?, file: StaticString = #filePath, line: UInt = #line) throws -> JSONRPCResponse {
    let data = try XCTUnwrap(data, "expected a response", file: file, line: line)
    guard case .response(let r) = try JSONRPCMessage.decode(data) else {
        XCTFail("not a response: \(String(decoding: data, as: UTF8.self))", file: file, line: line)
        throw JSONRPCError.invalidRequest()
    }
    return r
}

/// Arguments for one valid call of each tool, with the decoded call they must produce.
func sampleToolCalls() throws -> [(name: String, arguments: JSONValue, expected: DesktopToolCall)] {
    [
        (DesktopToolName.observe, ["mode": "ax+vision"], .observe(ObserveRequest(mode: .axVision))),
        (DesktopToolName.actBatch,
         ["steps": [["action": "wait", "ms": 10], ["action": "type_text", "text": "hi", "submit": true]], "cursor_speed": "fast"],
         .actBatch(try ActionBatchRequest(steps: [.wait(ms: 10), .typeText(text: "hi", submit: true)], cursorSpeed: .fast))),
        (DesktopToolName.annotate,
         ["items": [["kind": "box", "rect": ["x": 1, "y": 2, "width": 3, "height": 4]]], "duration_ms": 500],
         .annotate(AnnotateRequest(items: [OverlayItem(kind: .box, rect: Rect(x: 1, y: 2, width: 3, height: 4))], durationMs: 500))),
        (DesktopToolName.clearAnnotations, [:], .clearAnnotations),
        (DesktopToolName.requestConfirmation, ["summary": "Send mail", "risk": "high", "details": "to boss"],
         .requestConfirmation(ConfirmationRequest(summary: "Send mail", risk: .high, details: "to boss"))),
        (DesktopToolName.say, ["message": "hello", "duration_ms": 1500], .say(SayRequest(message: "hello", durationMs: 1500))),
        (DesktopToolName.done, ["summary": "finished"], .done(DoneRequest(summary: "finished"))),
    ]
}

// MARK: - Raw HTTP over BSD sockets (no URLSession quirks, full control of bytes)

enum RawHTTP {
    struct Reply { var status: Int; var headers: [String: String]; var body: Data; var raw: String }

    static func build(method: String = "POST", path: String = "/mcp", port: UInt16, token: String? = nil,
                      extraHeaders: [(String, String)] = [], body: Data = Data(), closeConnection: Bool = true,
                      contentLength: Int? = nil, host: String? = nil) -> Data {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host ?? "127.0.0.1:\(port)")\r\n"
        if let token { head += "Authorization: Bearer \(token)\r\n" }
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "Content-Type: application/json\r\nContent-Length: \(contentLength ?? body.count)\r\n"
        if closeConnection { head += "Connection: close\r\n" }
        head += "\r\n"
        var d = Data(head.utf8)
        d.append(body)
        return d
    }

    /// Sends bytes and reads until the peer closes or `timeout` passes.
    static func exchangeRaw(port: UInt16, _ bytes: Data, timeout: Int = 5) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            // Blocking socket I/O must stay off the cooperative pool or it starves the server under test.
            DispatchQueue.global().async { cont.resume(returning: blockingExchange(port: port, bytes, timeout: timeout)) }
        }
    }

    private static func blockingExchange(port: UInt16, _ bytes: Data, timeout: Int) -> String? {
        do {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var tv = timeval(tv_sec: timeout, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard ok == 0 else { return nil }
            var sent = 0
            let all = [UInt8](bytes)
            while sent < all.count {
                let n = all[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
                if n <= 0 { break }
                sent += n
            }
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                out.append(buf, count: n)
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    static func exchange(port: UInt16, _ bytes: Data) async -> Reply? {
        guard let raw = await exchangeRaw(port: port, bytes) else { return nil }
        return parse(raw)
    }

    static func parse(_ raw: String) -> Reply? {
        guard let split = raw.range(of: "\r\n\r\n") else { return nil }
        let head = raw[raw.startIndex..<split.lowerBound].components(separatedBy: "\r\n")
        let parts = head[0].split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for l in head.dropFirst() {
            if let c = l.firstIndex(of: ":") {
                headers[l[l.startIndex..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return Reply(status: status, headers: headers, body: Data(raw[split.upperBound...].utf8), raw: raw)
    }

    static func canConnect(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }
}

/// Runs `body` with an in-memory stdin/stdout pair; feeds `lines`, closes stdin, returns output lines.
func runPiped(lines: [Data], _ body: @escaping @Sendable (FileHandle, FileHandle) async -> Void) async -> [Data] {
    let inPipe = Pipe(), outPipe = Pipe()
    let reader = inPipe.fileHandleForReading, writer = outPipe.fileHandleForWriting
    let task = Task {
        await body(reader, writer)
        try? writer.close()
    }
    for l in lines { try? inPipe.fileHandleForWriting.write(contentsOf: LineFramer.frame(l)) }
    try? inPipe.fileHandleForWriting.close()
    await task.value
    let out = outPipe.fileHandleForReading.readDataToEndOfFile()
    var framer = LineFramer()
    var result = framer.push(out)
    if let rest = framer.flush() { result.append(rest) }
    return result
}

/// `XCTUnwrap` takes an autoclosure that cannot contain `await`; this takes an already-awaited value.
func unwrap<T>(_ value: T?, _ message: String = "unexpected nil", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let value else { XCTFail(message, file: file, line: line); throw UnwrapFailure() }
    return value
}
struct UnwrapFailure: Error {}
