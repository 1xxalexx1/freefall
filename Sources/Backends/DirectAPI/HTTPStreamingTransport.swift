import Foundation

/// Line-oriented streaming HTTP transport (SSE bodies are consumed line by line).
/// Cancelling the task that consumes `lines` must cancel the underlying request.
public protocol HTTPStreamingTransport: Sendable {
    func stream(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>)
}

public struct URLSessionStreamingTransport: HTTPStreamingTransport {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 120
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    public func stream(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw BackendError.transport("non-HTTP response")
        }
        let lines = AsyncThrowingStream<String, Error> { continuation in
            // Split on \n ourselves: `AsyncBytes.lines` drops empty lines, which SSE needs as event separators.
            let task = Task {
                do {
                    var buffer = [UInt8]()
                    for try await byte in bytes {
                        if byte == 0x0A {
                            continuation.yield(Self.decodeLine(buffer))
                            buffer.removeAll(keepingCapacity: true)
                        } else {
                            buffer.append(byte)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(Self.decodeLine(buffer)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http.statusCode, lines)
    }

    static func decodeLine(_ bytes: [UInt8]) -> String {
        var b = bytes[...]
        if b.last == 0x0D { b = b.dropLast() }
        return String(decoding: b, as: UTF8.self)
    }
}
