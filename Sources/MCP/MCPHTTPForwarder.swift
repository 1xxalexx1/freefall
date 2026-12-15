import Foundation
import FreefallCore

/// Forwards newline-delimited JSON-RPC lines to a `LocalMCPHTTPServer` over HTTP (bridge logic).
public struct MCPHTTPForwarder: Sendable {
    public let url: URL
    private let token: String
    private let session: URLSession
    private let diagnostics: @Sendable (String) -> Void

    /// Max concurrent loopback connections the forwarder keeps open to the app.
    public static let maxConnectionsPerHost = 4

    /// Loopback-only, keep-alive session configuration: no proxies, no cookies/cache, HTTP pipelining on,
    /// and up to `maxConnectionsPerHost` reusable connections so consecutive tool calls skip TCP setup.
    public static func makeConfiguration(timeout: TimeInterval = 900) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldUsePipelining = true
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        return config
    }

    /// A session that ignores system proxies (loopback only), reuses connections and allows long-running tool calls.
    public static func makeSession(timeout: TimeInterval = 900) -> URLSession {
        URLSession(configuration: makeConfiguration(timeout: timeout))
    }

    /// `diagnostics` receives human-readable failure descriptions; they never contain the token.
    public init(url: URL, token: String, session: URLSession? = nil,
                diagnostics: @escaping @Sendable (String) -> Void = { _ in }) {
        self.url = url
        self.token = token
        self.session = session ?? Self.makeSession()
        self.diagnostics = diagnostics
    }

    /// Returns the response line to emit, or `nil` when none is due (notifications, client responses).
    /// Transport failures for requests become JSON-RPC error responses so the client never hangs.
    public func forward(line: Data) async -> Data? {
        let message: JSONRPCMessage
        do { message = try JSONRPCMessage.decode(line) }
        catch {
            let err = (error as? JSONRPCError) ?? .parseError()
            return try? JSONRPCResponse(id: nil, error: err).encoded()
        }
        let requestID: JSONRPCID?
        if case .request(let r) = message { requestID = r.id } else { requestID = nil }

        func failure(_ text: String) -> Data? {
            diagnostics(text)
            guard let requestID else { return nil }
            return try? JSONRPCResponse(id: requestID, error: .server(text)).encoded()
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = line
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let data: Data, response: URLResponse
        do { (data, response) = try await sendWithRetry(req) }
        catch { return failure("Could not reach the Freefall app: \((error as? URLError).map { "\($0.code.rawValue)" } ?? "network error")") }
        guard let http = response as? HTTPURLResponse else { return failure("Freefall app sent a non-HTTP response") }

        switch http.statusCode {
        case 202, 204:
            return nil
        case 200:
            if let compact = Self.compact(data) { return compact }
            return failure("Freefall app sent an unreadable response")
        case 401:
            return failure("Freefall app rejected the bridge token (HTTP 401)")
        default:
            // A JSON-RPC error body (e.g. 400 parse error) is passed through; anything else is summarised.
            if let compact = Self.compact(data), (try? JSONRPCMessage.decode(compact)).map({ if case .response = $0 { true } else { false } }) == true {
                return compact
            }
            return failure("Freefall app returned HTTP \(http.statusCode)")
        }
    }

    /// Loopback socket hiccups that are worth exactly one quick retry.
    static func isTransient(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .networkConnectionLost, .cannotConnectToHost, .timedOut: return true
        default: return false
        }
    }

    /// Sends `request`, retrying once after a 40 ms backoff on a transient loopback `URLError`.
    private func sendWithRetry(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch where Self.isTransient(error) {
            diagnostics("Transient loopback error (\((error as? URLError)?.code.rawValue ?? 0)); retrying once")
            try await Task.sleep(for: .milliseconds(40))
            return try await session.data(for: request)
        }
    }

    /// Reads stdin-style lines until EOF and writes replies to `output`.
    public func run(input: FileHandle, output: FileHandle) async {
        await run(chunks: LineTransport.chunks(from: input), output: output)
    }

    public func run<S: AsyncSequence>(chunks: S, output: FileHandle) async where S.Element == Data {
        let me = self
        await LineTransport.run(chunks: chunks, sink: LineSink(output)) { line in await me.forward(line: line) }
    }

    private static func compact(_ data: Data) -> Data? {
        guard let value = try? JSONDecoder().decode(JSONValueBox.self, from: data).value,
              let s = try? value.jsonString() else { return nil }
        return Data(s.utf8)
    }
}

private struct JSONValueBox: Decodable {
    let value: JSONValue
    init(from decoder: Decoder) throws { value = try JSONValue(from: decoder) }
}
