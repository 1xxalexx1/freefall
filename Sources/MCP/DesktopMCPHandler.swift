import Foundation
import FreefallCore

/// Transport-independent MCP server logic (initialize / ping / tools/list / tools/call).
public struct DesktopMCPHandler: Sendable {
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let fallbackProtocolVersion = "2025-03-26"
    public static let serverName = "freefall-desktop"

    public let executor: any DesktopToolExecuting
    public let serverVersion: String

    public init(executor: any DesktopToolExecuting, serverVersion: String = "0.1.0") {
        self.executor = executor
        self.serverVersion = serverVersion
    }

    /// Returns the response to send, or `nil` for notifications and client responses.
    public func handle(_ message: JSONRPCMessage) async -> JSONRPCResponse? {
        switch message {
        case .request(let r): return await handle(request: r)
        case .notification, .response:
            // notifications/initialized, notifications/cancelled and anything else: accepted, never answered.
            // Requests are answered synchronously per call, so there is nothing in flight to cancel here.
            return nil
        }
    }

    /// Decodes one line/body, handles it and returns the encoded response (or `nil` if none is due).
    /// Undecodable input yields a JSON-RPC error response with a `null` id.
    public func handle(line: Data) async -> Data? {
        let response: JSONRPCResponse?
        do { response = await handle(try JSONRPCMessage.decode(line)) }
        catch let e as JSONRPCError { response = JSONRPCResponse(id: nil, error: e) }
        catch { response = JSONRPCResponse(id: nil, error: .internalError()) }
        return try? response?.encoded()
    }

    // MARK: Requests

    private func handle(request r: JSONRPCRequest) async -> JSONRPCResponse {
        switch r.method {
        case "initialize": return initialize(r)
        case "ping": return JSONRPCResponse(id: r.id, result: [:])
        case "tools/list": return toolsList(r)
        case "tools/call": return await toolsCall(r)
        default: return JSONRPCResponse(id: r.id, error: .methodNotFound(r.method))
        }
    }

    private func initialize(_ r: JSONRPCRequest) -> JSONRPCResponse {
        guard case .object(let p)? = r.params, let requested = p["protocolVersion"]?.stringValue else {
            return JSONRPCResponse(id: r.id, error: .invalidParams("initialize requires a string \"protocolVersion\""))
        }
        let version = Self.supportedProtocolVersions.contains(requested) ? requested : Self.fallbackProtocolVersion
        return JSONRPCResponse(id: r.id, result: [
            "protocolVersion": .string(version),
            "capabilities": ["tools": [:]],
            "serverInfo": ["name": .string(Self.serverName), "version": .string(serverVersion)],
        ])
    }

    private func toolsList(_ r: JSONRPCRequest) -> JSONRPCResponse {
        let tools: [JSONValue] = DesktopToolRegistry.tools.map {
            ["name": .string($0.name), "description": .string($0.description), "inputSchema": .object($0.inputSchema)]
        }
        return JSONRPCResponse(id: r.id, result: ["tools": .array(tools)])
    }

    private func toolsCall(_ r: JSONRPCRequest) async -> JSONRPCResponse {
        guard case .object(let p)? = r.params, let name = p["name"]?.stringValue else {
            return JSONRPCResponse(id: r.id, error: .invalidParams("tools/call requires a string \"name\""))
        }
        let argumentsJSON: String
        switch p["arguments"] {
        case nil, .some(.null): argumentsJSON = "{}"
        case .some(let a) where a.objectValue != nil:
            guard let s = try? a.jsonString() else {
                return JSONRPCResponse(id: r.id, error: .invalidParams("\"arguments\" could not be serialized"))
            }
            argumentsJSON = s
        default:
            return JSONRPCResponse(id: r.id, error: .invalidParams("\"arguments\" must be an object"))
        }
        guard DesktopToolRegistry.definition(named: name) != nil else {
            return JSONRPCResponse(id: r.id, error: .invalidParams("Unknown tool: \(name)"))
        }
        let call: DesktopToolCall
        do { call = try DesktopToolRegistry.decode(name: name, argumentsJSON: argumentsJSON) }
        catch { return JSONRPCResponse(id: r.id, result: DesktopToolOutput.error(Self.describe(error)).jsonValue) }
        let output = await executor.executeTool(call)
        return JSONRPCResponse(id: r.id, result: output.jsonValue)
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case DesktopToolError.invalidStepCount(let n): "desktop_act_batch needs 1-6 steps, got \(n)"
        case DesktopToolError.unknownTool(let t): "Unknown tool: \(t)"
        case DesktopToolError.invalidArguments(let tool, let reason): "Invalid arguments for \(tool): \(reason)"
        default: String(describing: error)
        }
    }
}
