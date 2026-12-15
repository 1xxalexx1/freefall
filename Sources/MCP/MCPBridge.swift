import Foundation

public struct MCPBridgeOptionsError: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String
}

public struct MCPBridgeOptions: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case forward(url: URL, token: String)
        case standalone
    }
    public var mode: Mode

    public static let tokenEnvVar = "FREEFALL_MCP_TOKEN"
    public static let usage = "usage: FreefallMCPBridge --url <http://127.0.0.1:PORT/mcp> [--token <token> | FREEFALL_MCP_TOKEN env] | --standalone"

    /// `arguments` excludes the executable name. The URL must be plain http on a loopback host so the
    /// bearer token can never be sent off-machine. Token may be supplied via `--token` or `FREEFALL_MCP_TOKEN`.
    public static func parse(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) throws -> MCPBridgeOptions {
        var url: String?, cliToken: String?, standalone = false
        var i = 0
        while i < arguments.count {
            switch arguments[i] {
            case "--standalone": standalone = true
            case "--url", "--token":
                let flag = arguments[i]
                guard i + 1 < arguments.count else { throw MCPBridgeOptionsError(description: "\(flag) needs a value") }
                i += 1
                if flag == "--url" { url = arguments[i] } else { cliToken = arguments[i] }
            default:
                throw MCPBridgeOptionsError(description: "unknown argument \(arguments[i])")
            }
            i += 1
        }
        if standalone {
            guard url == nil, cliToken == nil else { throw MCPBridgeOptionsError(description: "--standalone cannot be combined with --url/--token") }
            return MCPBridgeOptions(mode: .standalone)
        }
        let token = cliToken ?? environment[Self.tokenEnvVar]
        guard let url, let token, !token.isEmpty else { throw MCPBridgeOptionsError(description: "--url and --token (or \(Self.tokenEnvVar)) are required") }
        guard let parsed = URL(string: url), parsed.scheme == "http", let host = parsed.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host) else {
            throw MCPBridgeOptionsError(description: "--url must be http://127.0.0.1:PORT/mcp (loopback only)")
        }
        return MCPBridgeOptions(mode: .forward(url: parsed, token: token))
    }
}

public enum MCPBridge {
    /// Runs the bridge until `input` reaches EOF. Returns the process exit code. Diagnostics go to `errorOutput` only.
    public static func run(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment, input: FileHandle, output: FileHandle, errorOutput: FileHandle) async -> Int32 {
        let options: MCPBridgeOptions
        do { options = try MCPBridgeOptions.parse(arguments, environment: environment) }
        catch {
            writeError("FreefallMCPBridge: \(error)\n\(MCPBridgeOptions.usage)", to: errorOutput)
            return 2
        }
        switch options.mode {
        case .standalone:
            await StdioMCPServer(executor: NullDesktopExecutor()).run(input: input, output: output)
        case .forward(let url, let token):
            let forwarder = MCPHTTPForwarder(url: url, token: token) { writeError("FreefallMCPBridge: \($0)", to: errorOutput) }
            await forwarder.run(input: input, output: output)
        }
        return 0
    }

    private static func writeError(_ message: String, to handle: FileHandle) {
        try? handle.write(contentsOf: Data((message + "\n").utf8))
    }
}
