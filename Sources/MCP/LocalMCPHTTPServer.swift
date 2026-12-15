import Foundation
import Network
import Synchronization

public enum LocalMCPHTTPServerError: Error, Sendable, Equatable {
    case alreadyStarted
    case tokenGenerationFailed
    case listenerFailed(String)
}

/// Streamable-HTTP-style MCP endpoint (`POST /mcp`, JSON responses only) bound to 127.0.0.1.
/// Every request needs `Authorization: Bearer <per-session token>`.
public final class LocalMCPHTTPServer: Sendable {
    public static let path = "/mcp"
    public static let defaultMaxBodyBytes = 4 * 1024 * 1024

    private struct State {
        var listener: NWListener?
        var connections: [ObjectIdentifier: NWConnection] = [:]
    }

    private let handler: DesktopMCPHandler
    private let maxBodyBytes: Int
    private let queue = DispatchQueue(label: "freefall.mcp.http")
    private let state = Mutex(State())

    public init(executor: any DesktopToolExecuting, maxBodyBytes: Int = LocalMCPHTTPServer.defaultMaxBodyBytes) {
        self.handler = DesktopMCPHandler(executor: executor)
        self.maxBodyBytes = maxBodyBytes
    }

    /// Starts listening on 127.0.0.1 with an ephemeral port. Returns the port and the fresh bearer token.
    public func start() async throws -> (port: UInt16, token: String) {
        guard let token = MCPSecurity.makeToken() else { throw LocalMCPHTTPServerError.tokenGenerationFailed }

        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do { listener = try NWListener(using: params) }
        catch { throw LocalMCPHTTPServerError.listenerFailed(String(describing: error)) }

        let claimed = state.withLock { s -> Bool in
            guard s.listener == nil else { return false }
            s.listener = listener
            return true
        }
        guard claimed else { listener.cancel(); throw LocalMCPHTTPServerError.alreadyStarted }

        let queue = self.queue
        do {
            let port: UInt16 = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                let gate = ResumeOnce(cont)
                listener.stateUpdateHandler = { [weak listener] st in
                    switch st {
                    case .ready:
                        if let p = listener?.port?.rawValue, p != 0 { gate.resume(.success(p)) }
                        else { gate.resume(.failure(LocalMCPHTTPServerError.listenerFailed("no port assigned"))) }
                    case .failed(let e): gate.resume(.failure(LocalMCPHTTPServerError.listenerFailed(String(describing: e))))
                    case .cancelled: gate.resume(.failure(LocalMCPHTTPServerError.listenerFailed("cancelled")))
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in self?.accept(conn, token: token) }
                listener.start(queue: queue)
            }
            return (port, token)
        } catch {
            stop()
            throw error
        }
    }

    /// Stops listening and drops every open connection. Safe to call repeatedly.
    public func stop() {
        let (listener, conns) = state.withLock { s -> (NWListener?, [NWConnection]) in
            let result = (s.listener, Array(s.connections.values))
            s.listener = nil
            s.connections.removeAll()
            return result
        }
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for c in conns { c.cancel() }
    }

    // MARK: Connections

    private func accept(_ conn: NWConnection, token: String) {
        let key = ObjectIdentifier(conn)
        let running = state.withLock { s -> Bool in
            guard s.listener != nil else { return false }
            s.connections[key] = conn
            return true
        }
        guard running else { conn.cancel(); return }
        let handler = self.handler, maxBody = maxBodyBytes, queue = self.queue
        Task { [weak self] in
            await Self.serve(conn, queue: queue, token: token, handler: handler, maxBody: maxBody)
            self?.state.withLock { _ = $0.connections.removeValue(forKey: key) }
        }
    }

    private static func serve(_ conn: NWConnection, queue: DispatchQueue, token: String,
                              handler: DesktopMCPHandler, maxBody: Int) async {
        conn.start(queue: queue)
        var buffer = Data()
        loop: while true {
            switch HTTPRequestParser.parse(buffer, maxBodyBytes: maxBody) {
            case .incomplete:
                guard let chunk = await receive(conn) else { break loop }
                buffer.append(chunk)
            case .rejected(let r):
                _ = await send(conn, HTTPResponse.text(r.status, r.reason, close: true).serialized(), final: true)
                break loop
            case .complete(let request, let consumed):
                buffer = Data(buffer.dropFirst(consumed))
                var response = await route(request, token: token, handler: handler)
                if request.wantsClose { response.close = true }
                let sent = await send(conn, response.serialized(), final: response.close)
                if !sent || response.close { break loop }
            }
        }
        conn.cancel()
    }

    static func route(_ request: HTTPRequest, token: String, handler: DesktopMCPHandler) async -> HTTPResponse {
        guard request.path == path else { return .text(404, "Not found") }

        // DNS-rebinding guard: browsers always send Origin on cross-site requests, and rebinding changes Host.
        if let origin = request.headers["origin"], !MCPSecurity.isLoopbackOrigin(origin) {
            return .text(403, "Forbidden origin")
        }
        if let host = request.headers["host"], !MCPSecurity.isLoopbackHostHeader(host) {
            return .text(403, "Forbidden host")
        }

        guard let presented = MCPSecurity.bearerToken(from: request.headers["authorization"]),
              MCPSecurity.constantTimeEquals(presented, token) else {
            return .text(401, "Unauthorized", headers: [("WWW-Authenticate", "Bearer realm=\"freefall-mcp\"")])
        }

        guard request.method == "POST" else {
            return .text(405, "Method not allowed", headers: [("Allow", "POST")])
        }

        let message: JSONRPCMessage
        do { message = try JSONRPCMessage.decode(request.body) }
        catch {
            let err = (error as? JSONRPCError) ?? .parseError()
            let body = (try? JSONRPCResponse(id: nil, error: err).encoded()) ?? Data()
            return .json(body, status: 400)
        }

        guard case .request = message else {
            _ = await handler.handle(message)
            return .empty(202)
        }
        guard let response = await handler.handle(message), let body = try? response.encoded() else {
            return .text(500, "Internal error")
        }
        return .json(body)
    }

    private static func receive(_ conn: NWConnection) async -> Data? {
        await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, _ in
                if let data, !data.isEmpty { cont.resume(returning: data) } else { cont.resume(returning: nil) }
            }
        }
    }

    private static func send(_ conn: NWConnection, _ data: Data, final: Bool) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            conn.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
                      completion: .contentProcessed { cont.resume(returning: $0 == nil) })
        }
    }
}

private final class ResumeOnce<T: Sendable>: Sendable {
    private let cont: Mutex<CheckedContinuation<T, Error>?>
    init(_ cont: CheckedContinuation<T, Error>) { self.cont = Mutex(cont) }
    func resume(_ result: Result<T, Error>) {
        let c = cont.withLock { slot -> CheckedContinuation<T, Error>? in
            defer { slot = nil }
            return slot
        }
        c?.resume(with: result)
    }
}
