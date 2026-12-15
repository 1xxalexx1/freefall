import XCTest
@testable import FreefallCore

final class SettingsTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("freefall-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    func testDefaults() {
        let s = FreefallSettings.defaults
        XCTAssertEqual(s.hotkey, HotkeyConfig(keyCode: 49, modifiers: HotkeyConfig.controlMask))
        XCTAssertEqual(s.speedProfile, .default)
        XCTAssertEqual(s.maxCaptureDimension, 1280)
        XCTAssertTrue(s.auditLogEnabled)
        XCTAssertEqual(s.mode, .act)
        XCTAssertFalse(s.hybridSplit.enabled)
        XCTAssertEqual(s.privacyBlocklist, ["1Password", "Bitwarden", "Keychain Access", "Apple Passwords",
            "com.apple.Passwords", "com.1password.1password", "com.bitwarden.desktop", "com.apple.keychainaccess"])
        XCTAssertEqual(s.backends.map(\.kind), [.directAPI, .local, .agyACP, .claudeCLI])
        XCTAssertEqual(s.backends.first { $0.kind == .local }?.baseURL, "http://localhost:11434/v1")
        XCTAssertEqual(s.backends.first { $0.kind == .agyACP }?.command, ["agy", "acp", "--stdio", "--dangerously-skip-permissions"])
        XCTAssertNotNil(s.activeBackend)
    }

    func testMissingFileReturnsDefaults() throws {
        XCTAssertEqual(try SettingsStore(url: tempURL()).load(), .defaults)
    }

    func testRoundTrip() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SettingsStore(url: url)
        var s = FreefallSettings.defaults
        s.speedProfile = .fastest
        s.cursorSpeed = .human
        s.mode = .guide
        s.activeBackendID = "claude-cli"
        s.auditLogEnabled = false
        s.hybridSplit = HybridSplitConfig(enabled: true, plannerBackendID: "claude-cli", executorBackendID: "ollama-local")
        s.backends.append(BackendConfig(id: "x", name: "X", kind: .acp, command: ["foo"], model: "m", baseURL: nil, effort: "high"))
        try store.save(s)
        XCTAssertEqual(try store.load(), s)
        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(raw.contains("\"agy_acp\""))
    }

    func testPartialFileFillsDefaults() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"speedProfile":"careful"}"#.utf8).write(to: url)
        let s = try SettingsStore(url: url).load()
        XCTAssertEqual(s.speedProfile, .careful)
        XCTAssertEqual(s.maxCaptureDimension, 1280)
    }

    func testCorruptFileThrows() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        XCTAssertThrowsError(try SettingsStore(url: url).load())
    }

    func testDefaultURL() {
        XCTAssertTrue(SettingsStore.defaultURL.path.hasSuffix("Library/Application Support/Freefall/config.json"))
    }
}
