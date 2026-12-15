import Foundation
import FreefallCore

public enum MCPConfigError: Error, Sendable, Equatable {
    case invalidSessionID(String)
    case writeFailed(String)
}

/// Writes (and removes) the per-session `--mcp-config` file for the Claude CLI.
/// The file holds the bearer token: it is created 0600 and the token is never logged.
public final class MCPConfigWriter: Sendable {
    public enum Variant: Sendable, Equatable {
        /// `{"type":"http","url":...,"headers":{"Authorization":"Bearer ..."}}`
        case http
        /// `{"command":<bridge>,"args":["--url",...],"env":{"FREEFALL_MCP_TOKEN":...}}`
        case stdio(bridgePath: String)
    }

    public let sessionID: String
    public let fileURL: URL
    private let directory: URL

    /// `sessionID` may contain only letters, digits, `-` and `_`.
    public init(sessionID: String, directory: URL = URL(fileURLWithPath: "/tmp", isDirectory: true)) throws {
        guard !sessionID.isEmpty, sessionID.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F }) else {
            throw MCPConfigError.invalidSessionID(sessionID)
        }
        self.sessionID = sessionID
        self.directory = directory
        self.fileURL = directory.appendingPathComponent("freefall-mcp-\(sessionID).json")
    }

    public static func configJSON(port: UInt16, token: String, variant: Variant) throws -> String {
        let url = "http://127.0.0.1:\(port)/mcp"
        let server: JSONValue
        switch variant {
        case .http:
            server = ["type": "http", "url": .string(url), "headers": ["Authorization": .string("Bearer \(token)")]]
        case .stdio(let bridge):
            server = [
                "command": .string(bridge),
                "args": ["--url", .string(url)],
                "env": [MCPBridgeOptions.tokenEnvVar: .string(token)],
            ]
        }
        return try JSONValue.object(["mcpServers": ["freefall": server]]).jsonString()
    }

    /// Atomically (temp file created 0600 with O_EXCL, then renamed) writes the config. Returns its URL.
    @discardableResult
    public func write(port: UInt16, token: String, variant: Variant = .http) throws -> URL {
        let json = try Self.configJSON(port: port, token: token, variant: variant)
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let tmp = directory.appendingPathComponent(".freefall-mcp-\(sessionID).\(UUID().uuidString).tmp").path
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw MCPConfigError.writeFailed("open failed (errno \(errno))") }
        var committed = false
        defer { if !committed { unlink(tmp) } }
        guard fchmod(fd, 0o600) == 0 else { close(fd); throw MCPConfigError.writeFailed("fchmod failed (errno \(errno))") }
        let bytes = Array(json.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; close(fd); throw MCPConfigError.writeFailed("write failed (errno \(errno))") }
            offset += n
        }
        guard close(fd) == 0 else { throw MCPConfigError.writeFailed("close failed (errno \(errno))") }
        guard rename(tmp, fileURL.path) == 0 else { throw MCPConfigError.writeFailed("rename failed (errno \(errno))") }
        committed = true
        return fileURL
    }

    /// Deletes the config file. Idempotent; call explicitly when the session ends.
    public func remove() {
        unlink(fileURL.path)
    }
}
