import Foundation

/// Serialises writes of newline-terminated lines to a FileHandle.
actor LineSink {
    private let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
    func write(_ message: Data) {
        try? handle.write(contentsOf: LineFramer.frame(message))
    }
}

enum LineTransport {
    /// Blocking reads on a dedicated thread, surfaced as an AsyncStream. Finishes at EOF.
    static func chunks(from handle: FileHandle) -> AsyncStream<Data> {
        AsyncStream { cont in
            let thread = Thread {
                while true {
                    let d = handle.availableData
                    if d.isEmpty { break }
                    cont.yield(d)
                }
                cont.finish()
            }
            thread.name = "freefall.mcp.stdin"
            thread.start()
        }
    }

    /// Frames incoming chunks into lines, handles each line concurrently (so a long tools/call does not
    /// block pings or cancellations) and writes any reply. Returns after EOF once all work finished.
    static func run<S: AsyncSequence>(chunks: S, sink: LineSink,
                                      handle: @escaping @Sendable (Data) async -> Data?) async where S.Element == Data {
        var framer = LineFramer()
        await withTaskGroup(of: Void.self) { group in
            func submit(_ line: Data) {
                group.addTask {
                    if let reply = await handle(line) { await sink.write(reply) }
                }
            }
            do {
                for try await chunk in chunks {
                    for line in framer.push(chunk) { submit(line) }
                }
            } catch {}
            if let rest = framer.flush() { submit(rest) }
            await group.waitForAll()
        }
    }
}

/// Newline-delimited JSON-RPC over stdin/stdout-style streams.
public struct StdioMCPServer: Sendable {
    public let handler: DesktopMCPHandler

    public init(handler: DesktopMCPHandler) { self.handler = handler }
    public init(executor: any DesktopToolExecuting) { self.handler = DesktopMCPHandler(executor: executor) }

    /// Reads lines from `input` until EOF, writing one response line per request to `output`.
    public func run(input: FileHandle, output: FileHandle) async {
        await run(chunks: LineTransport.chunks(from: input), output: output)
    }

    /// Same, from any chunk source (tests, in-memory feeds).
    public func run<S: AsyncSequence>(chunks: S, output: FileHandle) async where S.Element == Data {
        let handler = self.handler
        await LineTransport.run(chunks: chunks, sink: LineSink(output)) { line in await handler.handle(line: line) }
    }
}
