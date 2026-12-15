import Foundation
import Security

/// Abstraction over secret storage so tests can use a fake.
public protocol SecretStoring: Sendable {
    func secret(for account: String) throws -> String?
    func setSecret(_ value: String, for account: String) throws
    func removeSecret(for account: String) throws
}

public enum KeychainError: Error, Sendable, Equatable, CustomStringConvertible {
    case unexpectedStatus(Int32)
    case invalidData

    public var description: String {
        switch self {
        case .unexpectedStatus(let s):
            let msg = SecCopyErrorMessageString(s, nil) as String? ?? "unknown"
            return "Keychain error \(s): \(msg)"
        case .invalidData: return "Keychain item was not valid UTF-8"
        }
    }
}

/// Generic-password items under service `com.freefall.apikeys`; the account is the provider name.
public struct KeychainStore: SecretStoring {
    public static let defaultService = "com.freefall.apikeys"
    public let service: String

    public init(service: String = KeychainStore.defaultService) { self.service = service }

    private func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func secret(for account: String) throws -> String? {
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        guard let data = item as? Data, let s = String(data: data, encoding: .utf8) else { throw KeychainError.invalidData }
        return s
    }

    public func setSecret(_ value: String, for account: String) throws {
        let data = Data(value.utf8)
        let update = SecItemUpdate(baseQuery(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.unexpectedStatus(update) }
        var add = baseQuery(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    public func removeSecret(for account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
    }
}

/// Well-known providers with an API key slot.
public enum KeyProvider: String, Sendable, CaseIterable {
    case anthropic, openai, gemini, openrouter, groq

    public var environmentVariable: String {
        switch self {
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .openai: return "OPENAI_API_KEY"
        case .gemini: return "GEMINI_API_KEY"
        case .openrouter: return "OPENROUTER_API_KEY"
        case .groq: return "GROQ_API_KEY"
        }
    }

    /// Keychain account name.
    public var account: String { rawValue }

    /// Maps an OpenAI-compatible base URL to its key slot; nil for unknown hosts.
    public static func forHost(_ host: String?) -> KeyProvider? {
        guard let host = host?.lowercased() else { return nil }
        if host == "api.openai.com" { return .openai }
        if host == "openrouter.ai" || host.hasSuffix(".openrouter.ai") { return .openrouter }
        if host == "api.groq.com" { return .groq }
        return nil
    }
}

/// Resolves API keys: Keychain first, then the provider's environment variable.
/// Never logs or prints key material.
public struct APIKeyResolver: Sendable {
    private let store: (any SecretStoring)?
    private let environment: [String: String]

    public init(store: (any SecretStoring)? = KeychainStore(),
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.store = store
        self.environment = environment
    }

    /// Key for a well-known provider, or nil if none is configured.
    public func key(for provider: KeyProvider) throws -> String? {
        try lookup(account: provider.account, envVar: provider.environmentVariable)
    }

    /// Key for a direct-API provider. Local OpenAI-compatible servers and unknown hosts
    /// only consult the Keychain (account = host); no env var is ever sent to an unknown host.
    public func apiKey(for provider: DirectAPIBackend.Provider) throws -> String? {
        switch provider {
        case .anthropic: return try key(for: KeyProvider.anthropic)
        case .gemini: return try key(for: KeyProvider.gemini)
        case .openAICompatible(let baseURL):
            if let known = KeyProvider.forHost(baseURL.host) { return try key(for: known) }
            guard let host = baseURL.host else { return nil }
            return try lookup(account: host, envVar: nil)
        }
    }

    private func lookup(account: String, envVar: String?) throws -> String? {
        var storeError: Error?
        do {
            if let s = try store?.secret(for: account), !s.isEmpty { return s }
        } catch {
            storeError = error
        }
        if let envVar, let v = environment[envVar]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            return v
        }
        if let storeError { throw storeError }
        return nil
    }
}
