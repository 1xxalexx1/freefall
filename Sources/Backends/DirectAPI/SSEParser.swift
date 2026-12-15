import Foundation

public struct SSEEvent: Sendable, Equatable {
    public var event: String?
    public var data: String
    public init(event: String? = nil, data: String) { self.event = event; self.data = data }
    /// OpenAI-style end-of-stream sentinel.
    public var isDone: Bool { data == "[DONE]" }
}

/// Incremental Server-Sent Events parser. Feed arbitrary chunks (or single lines);
/// complete events come back as soon as their terminating blank line arrives.
public struct SSEParser: Sendable {
    private var buffer: [UInt8] = []
    private var skipLeadingLF = false
    private var eventName: String?
    private var dataLines: [String] = []

    public init() {}

    public mutating func feed(_ chunk: String) -> [SSEEvent] {
        var out: [SSEEvent] = []
        for byte in chunk.utf8 {
            if skipLeadingLF {
                skipLeadingLF = false
                if byte == 0x0A { continue }
            }
            switch byte {
            case 0x0A:
                processLine(&out)
            case 0x0D:
                processLine(&out)
                skipLeadingLF = true   // swallow the \n of a \r\n pair, even across chunks
            default:
                buffer.append(byte)
            }
        }
        return out
    }

    /// Convenience for line-oriented transports (line has no terminator).
    public mutating func feedLine(_ line: String) -> [SSEEvent] { feed(line + "\n") }

    /// Flushes a trailing partial line and any event not terminated by a blank line.
    public mutating func finish() -> [SSEEvent] {
        var out: [SSEEvent] = []
        if !buffer.isEmpty { processLine(&out) }
        dispatch(&out)
        return out
    }

    private mutating func processLine(_ out: inout [SSEEvent]) {
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: true)
        if line.isEmpty { dispatch(&out); return }
        if line.hasPrefix(":") { return }
        let field: Substring, value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            var v = line[line.index(after: colon)...]
            if v.first == " " { v = v.dropFirst() }
            value = v
        } else {
            field = line[...]; value = ""
        }
        switch field {
        case "event": eventName = String(value)
        case "data": dataLines.append(String(value))
        default: break   // id, retry and unknown fields are irrelevant here
        }
    }

    private mutating func dispatch(_ out: inout [SSEEvent]) {
        defer { eventName = nil; dataLines.removeAll() }
        guard !dataLines.isEmpty else { return }
        out.append(SSEEvent(event: eventName, data: dataLines.joined(separator: "\n")))
    }
}
