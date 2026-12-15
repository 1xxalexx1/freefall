import Foundation

/// Errors thrown by model backends. Messages never contain API keys.
public enum BackendError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    case missingAPIKey(provider: String)
    case http(status: Int, body: String)
    case stream(String)
    case transport(String)
    case invalidRequest(String)
    case noSession
    case turnInFlight
    case unsupportedConfig(String)
    case fixture(String)

    /// HTTP status for `.http`, otherwise nil.
    public var status: Int? {
        if case .http(let s, _) = self { return s }
        return nil
    }

    public var description: String {
        switch self {
        case .missingAPIKey(let p): return "No API key for \(p). Add one in the Keychain or set its environment variable."
        case .http(let s, let b): return b.isEmpty ? "HTTP \(s)" : "HTTP \(s): \(b)"
        case .stream(let m): return "Stream error: \(m)"
        case .transport(let m): return "Network error: \(m)"
        case .invalidRequest(let m): return "Invalid request: \(m)"
        case .noSession: return "No active session; call startSession first."
        case .turnInFlight: return "A turn is already in flight."
        case .unsupportedConfig(let m): return "Unsupported backend configuration: \(m)"
        case .fixture(let m): return "Fixture error: \(m)"
        }
    }

    public var errorDescription: String? { description }

    /// Trims an error body to a readable size and scrubs the key if the server echoed it.
    static func scrub(_ raw: String, key: String?, limit: Int = 500) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key, !key.isEmpty { s = s.replacingOccurrences(of: key, with: "[redacted]") }
        if s.count > limit { s = String(s.prefix(limit)) + "…" }
        return s
    }
}
