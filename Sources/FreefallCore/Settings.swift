import Foundation

public enum SpeedProfile: String, Sendable, Codable, Equatable, CaseIterable {
    case careful, `default`, fastest
}

public enum BackendKind: String, Sendable, Codable, Equatable, CaseIterable {
    case directAPI = "direct_api"
    case local
    case agyACP = "agy_acp"
    case claudeCLI = "claude_cli"
    case agyCLI = "agy_cli"
    case acp
}

public struct BackendConfig: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var kind: BackendKind
    public var command: [String]
    public var model: String
    public var baseURL: String?
    public var effort: String?
    public init(id: String, name: String, kind: BackendKind, command: [String] = [], model: String,
                baseURL: String? = nil, effort: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.command = command
        self.model = model; self.baseURL = baseURL; self.effort = effort
    }
}

public struct HotkeyConfig: Sendable, Equatable, Codable {
    public var keyCode: Int
    /// Bitmask using NSEvent.ModifierFlags / CGEventFlags device-independent raw values.
    public var modifiers: UInt64
    public init(keyCode: Int, modifiers: UInt64) { self.keyCode = keyCode; self.modifiers = modifiers }

    public static let controlMask: UInt64 = 1 << 18
    public static let optionMask: UInt64 = 1 << 19
    public static let shiftMask: UInt64 = 1 << 17
    public static let commandMask: UInt64 = 1 << 20
    public static let spaceKeyCode = 49
    public static let defaultHotkey = HotkeyConfig(keyCode: spaceKeyCode, modifiers: controlMask)
}

public struct HybridSplitConfig: Sendable, Equatable, Codable {
    public var enabled: Bool
    public var plannerBackendID: String?
    public var executorBackendID: String?
    public init(enabled: Bool = false, plannerBackendID: String? = nil, executorBackendID: String? = nil) {
        self.enabled = enabled; self.plannerBackendID = plannerBackendID; self.executorBackendID = executorBackendID
    }
}

public struct FreefallSettings: Sendable, Equatable, Codable {
    public var hotkey: HotkeyConfig
    public var speedProfile: SpeedProfile
    public var cursorSpeed: CursorSpeed
    public var activeBackendID: String
    public var backends: [BackendConfig]
    public var hybridSplit: HybridSplitConfig
    public var maxCaptureDimension: Int
    public var privacyBlocklist: [String]
    public var auditLogEnabled: Bool
    public var mode: AgentMode

    public static let defaultBackends: [BackendConfig] = [
        BackendConfig(id: "direct-api", name: "Direct API", kind: .directAPI, model: "claude-sonnet-4-5",
                      baseURL: "https://api.anthropic.com"),
        BackendConfig(id: "ollama-local", name: "Local Ollama", kind: .local, model: "qwen2.5vl:7b",
                      baseURL: "http://localhost:11434/v1"),
        BackendConfig(id: "agy-acp", name: "agy (ACP)", kind: .agyACP,
                      command: ["agy", "acp", "--stdio", "--dangerously-skip-permissions"], model: "gemini-4-hydrogen"),
        BackendConfig(id: "claude-cli", name: "Claude CLI", kind: .claudeCLI, command: ["claude"],
                      model: "sonnet", effort: "medium"),
    ]

    public static let defaultPrivacyBlocklist = [
        "1Password", "Bitwarden", "Keychain Access", "Apple Passwords",
        "com.apple.Passwords", "com.1password.1password", "com.bitwarden.desktop", "com.apple.keychainaccess",
    ]

    public static let defaults = FreefallSettings()

    public init(hotkey: HotkeyConfig = .defaultHotkey,
                speedProfile: SpeedProfile = .default,
                cursorSpeed: CursorSpeed = .fast,
                activeBackendID: String = "direct-api",
                backends: [BackendConfig] = FreefallSettings.defaultBackends,
                hybridSplit: HybridSplitConfig = HybridSplitConfig(),
                maxCaptureDimension: Int = 1280,
                privacyBlocklist: [String] = FreefallSettings.defaultPrivacyBlocklist,
                auditLogEnabled: Bool = true,
                mode: AgentMode = .act) {
        self.hotkey = hotkey; self.speedProfile = speedProfile; self.cursorSpeed = cursorSpeed
        self.activeBackendID = activeBackendID; self.backends = backends; self.hybridSplit = hybridSplit
        self.maxCaptureDimension = maxCaptureDimension; self.privacyBlocklist = privacyBlocklist
        self.auditLogEnabled = auditLogEnabled; self.mode = mode
    }

    /// Missing keys fall back to defaults so older config files keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FreefallSettings.defaults
        hotkey = try c.decodeIfPresent(HotkeyConfig.self, forKey: .hotkey) ?? d.hotkey
        speedProfile = try c.decodeIfPresent(SpeedProfile.self, forKey: .speedProfile) ?? d.speedProfile
        cursorSpeed = try c.decodeIfPresent(CursorSpeed.self, forKey: .cursorSpeed) ?? d.cursorSpeed
        activeBackendID = try c.decodeIfPresent(String.self, forKey: .activeBackendID) ?? d.activeBackendID
        backends = try c.decodeIfPresent([BackendConfig].self, forKey: .backends) ?? d.backends
        hybridSplit = try c.decodeIfPresent(HybridSplitConfig.self, forKey: .hybridSplit) ?? d.hybridSplit
        maxCaptureDimension = try c.decodeIfPresent(Int.self, forKey: .maxCaptureDimension) ?? d.maxCaptureDimension
        privacyBlocklist = try c.decodeIfPresent([String].self, forKey: .privacyBlocklist) ?? d.privacyBlocklist
        auditLogEnabled = try c.decodeIfPresent(Bool.self, forKey: .auditLogEnabled) ?? d.auditLogEnabled
        mode = try c.decodeIfPresent(AgentMode.self, forKey: .mode) ?? d.mode
    }

    public var activeBackend: BackendConfig? { backends.first { $0.id == activeBackendID } }
}

public struct SettingsStore: Sendable {
    public let url: URL

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Freefall", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    public init(url: URL = SettingsStore.defaultURL) { self.url = url }

    /// Returns defaults when the file does not exist; throws if it exists but is unreadable/corrupt.
    public func load() throws -> FreefallSettings {
        guard FileManager.default.fileExists(atPath: url.path) else { return .defaults }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(FreefallSettings.self, from: data)
    }

    /// Atomic write (temp file + rename), creating the parent directory if needed.
    public func save(_ settings: FreefallSettings) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(settings).write(to: url, options: .atomic)
    }
}
