import Foundation
import Testing
import FreefallCore
import Backends
@testable import HUD

/// Thread-safe in-memory `SecretStoring` fake so tests never touch the real Keychain.
final class FakeSecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]

    init(_ initial: [String: String] = [:]) {
        storage = initial
    }

    var snapshot: [String: String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func secret(for account: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[account]
    }

    func setSecret(_ value: String, for account: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage[account] = value
    }

    func removeSecret(for account: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage[account] = nil
    }
}

@MainActor
struct SettingsViewModelTests {
    private func makeVM(settings: FreefallSettings = .defaults,
                        secrets: (any SecretStoring)? = FakeSecretStore()) -> SettingsViewModel {
        SettingsViewModel(settings: settings, secrets: secrets)
    }

    private func expectError(_ body: @MainActor () throws -> Void, _ expected: SettingsValidationError) {
        do {
            try body()
            Issue.record("Expected error \(expected)")
        } catch let error as SettingsValidationError {
            #expect(error == expected)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    // MARK: custom ACP backends

    @Test func addCustomACPBackendAppendsAndSelects() throws {
        let vm = makeVM()
        var changes = 0
        vm.onSettingsChange = { _ in changes += 1 }
        let backend = try vm.addCustomACPBackend(name: "  my-acp-agent ",
                                                 command: "my-agent acp --stdio",
                                                 model: " gemini-4-hydrogen ")
        #expect(backend.kind == .acp)
        #expect(backend.id.hasPrefix("acp-"))
        #expect(backend.command == ["my-agent", "acp", "--stdio"])
        #expect(backend.model == "gemini-4-hydrogen")
        #expect(vm.settings.backends.contains { $0.id == backend.id })
        #expect(vm.selectedBackendID == backend.id)
        #expect(vm.newACPName.isEmpty && vm.newACPCommand.isEmpty && vm.newACPModel.isEmpty)
        #expect(changes == 1)
    }

    @Test func addCustomACPValidation() {
        let vm = makeVM()
        expectError({ try vm.addCustomACPBackend(name: "", command: "x", model: "m") }, .nameRequired)
        expectError({ try vm.addCustomACPBackend(name: "n", command: "x", model: " ") }, .modelRequired)
        expectError({ try vm.addCustomACPBackend(name: "n", command: "   ", model: "m") }, .commandRequired)
        expectError({ try vm.addCustomACPBackend(name: "Direct API", command: "x", model: "m") }, .duplicateName)
        #expect(vm.settings.backends.count == FreefallSettings.defaults.backends.count)
    }

    @Test func removeBackendRules() throws {
        let vm = makeVM()
        let custom = try vm.addCustomACPBackend(name: "extra", command: "extra acp", model: "m")
        vm.setPlannerBackend(id: custom.id)

        expectError({ try vm.removeBackend(id: "direct-api") }, .cannotRemoveActiveBackend)
        try vm.removeBackend(id: custom.id)
        #expect(!vm.settings.backends.contains { $0.id == custom.id })
        #expect(vm.settings.hybridSplit.plannerBackendID == nil)
        #expect(vm.selectedBackendID == vm.settings.activeBackendID)
    }

    @Test func cannotRemoveLastBackend() {
        let single = FreefallSettings(activeBackendID: "only", backends: [
            BackendConfig(id: "only", name: "Only", kind: .local, model: "m"),
        ])
        let vm = makeVM(settings: single)
        expectError({ try vm.removeBackend(id: "only") }, .cannotRemoveLastBackend)
    }

    @Test func activateBackendUpdatesSettings() {
        let vm = makeVM()
        var changed: [FreefallSettings] = []
        vm.onSettingsChange = { changed.append($0) }
        vm.activateBackend(id: "claude-cli")
        #expect(vm.settings.activeBackendID == "claude-cli")
        #expect(vm.selectedBackendID == "claude-cli")
        #expect(changed.count == 1)
        #expect(changed[0].activeBackendID == "claude-cli")
    }

    @Test func editBackendFields() {
        let vm = makeVM()
        vm.setBaseURL("https://openrouter.ai/api/v1 ", forBackend: "direct-api")
        vm.setModel(" claude-opus-4-6 ", forBackend: "direct-api")
        vm.setEffort("high", forBackend: "claude-cli")
        vm.setCommand("claude --debug", forBackend: "claude-cli")
        let direct = vm.settings.backends.first { $0.id == "direct-api" }!
        let claude = vm.settings.backends.first { $0.id == "claude-cli" }!
        #expect(direct.baseURL == "https://openrouter.ai/api/v1")
        #expect(direct.model == "claude-opus-4-6")
        #expect(claude.effort == "high")
        #expect(claude.command == ["claude", "--debug"])
    }

    // MARK: routing & speed

    @Test func routingSetters() {
        let vm = makeVM()
        vm.setSpeedProfile(.fastest)
        vm.setCursorSpeed(.human)
        vm.setMaxCaptureDimension(1024)
        #expect(vm.settings.speedProfile == .fastest)
        #expect(vm.settings.cursorSpeed == .human)
        #expect(vm.settings.maxCaptureDimension == 1024)
        vm.setMaxCaptureDimension(999)
        #expect(vm.settings.maxCaptureDimension == 1024)
    }

    // MARK: hybrid split

    @Test func hybridSplitNeedsPlannerAndExecutor() {
        let vm = makeVM()
        #expect(vm.settings.hybridSplit.enabled == false)
        #expect(!vm.setHybridEnabled(true))
        #expect(vm.settings.hybridSplit.enabled == false)
        #expect(vm.hybridIssues.count == 2)

        vm.setPlannerBackend(id: "direct-api")
        #expect(!vm.setHybridEnabled(true))
        vm.setExecutorBackend(id: "direct-api")
        #expect(vm.hybridIssues == ["Planner and executor must be different backends"])
        #expect(!vm.setHybridEnabled(true))

        vm.setExecutorBackend(id: "ollama-local")
        #expect(vm.hybridIssues.isEmpty)
        #expect(vm.setHybridEnabled(true))
        #expect(vm.settings.hybridSplit.enabled == true)
        #expect(vm.settings.hybridSplit.plannerBackendID == "direct-api")
        #expect(vm.settings.hybridSplit.executorBackendID == "ollama-local")

        #expect(vm.setHybridEnabled(false))
        #expect(vm.settings.hybridSplit.enabled == false)
    }

    // MARK: privacy & safety

    @Test func blocklistEdits() {
        let vm = makeVM()
        var changes = 0
        vm.onSettingsChange = { _ in changes += 1 }
        vm.newBlocklistEntry = " Enpass "
        #expect(vm.addBlocklistApp(vm.newBlocklistEntry))
        #expect(vm.settings.privacyBlocklist.contains("Enpass"))
        #expect(vm.newBlocklistEntry.isEmpty)
        #expect(!vm.addBlocklistApp("Enpass"))
        #expect(!vm.addBlocklistApp("  "))
        #expect(vm.removeBlocklistApp("Enpass"))
        #expect(!vm.removeBlocklistApp("Enpass"))
        #expect(!vm.settings.privacyBlocklist.contains("Enpass"))
        #expect(changes == 2)
    }

    @Test func auditToggleAndHotkeyPresets() {
        let vm = makeVM()
        vm.setAuditLogEnabled(false)
        #expect(vm.settings.auditLogEnabled == false)
        #expect(vm.selectedHotkeyPreset == .controlSpace)
        vm.setHotkeyPreset(.optionSpace)
        #expect(vm.settings.hotkey == HotkeyPreset.optionSpace.config)
        #expect(vm.selectedHotkeyPreset == .optionSpace)
        vm.setHotkeyPreset(.commandShiftSpace)
        #expect(vm.settings.hotkey.modifiers == HotkeyConfig.commandMask | HotkeyConfig.shiftMask)
        #expect(vm.settings.hotkey.keyCode == HotkeyConfig.spaceKeyCode)
    }

    // MARK: API keys

    @Test func apiKeyAccountResolution() {
        let backends = FreefallSettings.defaultBackends
        let byName = Dictionary(uniqueKeysWithValues: backends.map { ($0.name, $0) })
        #expect(SettingsViewModel.apiKeyAccount(for: byName["Direct API"]!) == "anthropic")
        #expect(SettingsViewModel.apiKeyAccount(for: byName["Local Ollama"]!) == nil)
        #expect(SettingsViewModel.apiKeyAccount(for: byName["Claude CLI"]!) == nil)

        func account(_ baseURL: String) -> String? {
            SettingsViewModel.apiKeyAccount(for: BackendConfig(id: "x", name: "x", kind: .directAPI, model: "m", baseURL: baseURL))
        }
        #expect(account("https://api.anthropic.com/v1") == "anthropic")
        #expect(account("https://anthropic.com/v1") == "anthropic")
        #expect(account("https://generativelanguage.googleapis.com/v1") == "gemini")
        #expect(account("https://googleapis.com/v1") == "gemini")

        // Lookalike domains must NOT map to Anthropic or Gemini Keychain slots.
        #expect(account("https://evil-anthropic.com/v1") == "evil-anthropic.com")
        #expect(account("https://anthropic.com.evil.com/v1") == "anthropic.com.evil.com")
        #expect(account("https://evil-generativelanguage.com/v1") == "evil-generativelanguage.com")
        #expect(account("https://evilgoogleapis.com/v1") == "evilgoogleapis.com")
    }

    @Test func saveAPIKeyThroughFakeStore() throws {
        let store = FakeSecretStore()
        let vm = makeVM(secrets: store)
        let direct = vm.settings.backends.first { $0.id == "direct-api" }!
        #expect(!vm.hasStoredAPIKey(for: direct))
        vm.apiKeyDraft = "  sk-test-123  "
        try vm.saveAPIKey(vm.apiKeyDraft, for: direct)
        #expect(store.snapshot == ["anthropic": "sk-test-123"])
        #expect(vm.apiKeyDraft.isEmpty)
        #expect(vm.hasStoredAPIKey(for: direct))
        #expect(vm.lastSavedKeyAccount == "anthropic")
        try vm.removeAPIKey(for: direct)
        #expect(store.snapshot.isEmpty)
        #expect(!vm.hasStoredAPIKey(for: direct))
    }

    @Test func apiKeyValidation() {
        let vm = makeVM()
        let direct = vm.settings.backends.first { $0.id == "direct-api" }!
        let claude = vm.settings.backends.first { $0.id == "claude-cli" }!
        expectError({ try vm.saveAPIKey("  ", for: direct) }, .keyRequired)
        expectError({ try vm.saveAPIKey("k", for: claude) }, .notDirectAPIBackend)
        let noStore = SettingsViewModel(settings: .defaults, secrets: nil)
        expectError({ try noStore.saveAPIKey("k", for: direct) }, .noSecretStore)
        #expect(!noStore.hasStoredAPIKey(for: direct))
    }

    // MARK: settings window

    @Test func settingsWindowControllerShowHideToggle() {
        let vm = makeVM()
        let controller = SettingsWindowController(
            viewModel: vm,
            permissionProvider: StaticPermissionProvider(table: [:]))
        #expect(!controller.isVisible)
        controller.show()
        #expect(controller.isVisible)
        controller.toggle()
        #expect(!controller.isVisible)
        controller.toggle()
        #expect(controller.isVisible)
        controller.hide()
        #expect(!controller.isVisible)
    }
}
