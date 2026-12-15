import AppKit
import SwiftUI
import FreefallCore
import Control
import Backends

// MARK: - Hotkey presets

/// Named hotkey presets offered in the Privacy & Safety tab.
public enum HotkeyPreset: String, Sendable, Equatable, CaseIterable, Identifiable {
    case controlSpace = "Ctrl+Space"
    case optionSpace = "Opt+Space"
    case commandShiftSpace = "Cmd+Shift+Space"

    public var id: String { rawValue }

    public var config: HotkeyConfig {
        switch self {
        case .controlSpace:
            return HotkeyConfig(keyCode: HotkeyConfig.spaceKeyCode, modifiers: HotkeyConfig.controlMask)
        case .optionSpace:
            return HotkeyConfig(keyCode: HotkeyConfig.spaceKeyCode, modifiers: HotkeyConfig.optionMask)
        case .commandShiftSpace:
            return HotkeyConfig(keyCode: HotkeyConfig.spaceKeyCode,
                                modifiers: HotkeyConfig.commandMask | HotkeyConfig.shiftMask)
        }
    }

    /// The preset matching a stored config, nil for custom combos.
    public static func preset(for config: HotkeyConfig) -> HotkeyPreset? {
        allCases.first { $0.config == config }
    }
}

// MARK: - Validation errors

public enum SettingsValidationError: Error, Equatable, Sendable, CustomStringConvertible {
    case nameRequired
    case modelRequired
    case commandRequired
    case duplicateName
    case keyRequired
    case unknownBackend
    case cannotRemoveActiveBackend
    case cannotRemoveLastBackend
    case notDirectAPIBackend
    case noSecretStore

    public var description: String {
        switch self {
        case .nameRequired: return "Name is required"
        case .modelRequired: return "Model is required"
        case .commandRequired: return "Command is required"
        case .duplicateName: return "A backend with this name already exists"
        case .keyRequired: return "Enter an API key first"
        case .unknownBackend: return "Unknown backend"
        case .cannotRemoveActiveBackend: return "The active backend cannot be removed"
        case .cannotRemoveLastBackend: return "The last backend cannot be removed"
        case .notDirectAPIBackend: return "Only Direct API backends store API keys"
        case .noSecretStore: return "No secret store configured"
        }
    }
}

// MARK: - View model

@MainActor
@Observable
public final class SettingsViewModel {
    public static let allowedCaptureDimensions = [640, 1024, 1280, 1600]

    public private(set) var settings: FreefallSettings
    /// Backend row selected for editing (defaults to the active backend).
    public var selectedBackendID: String?

    // Drafts for the Add Custom ACP form.
    public var newACPName = ""
    public var newACPCommand = ""
    public var newACPModel = ""

    // Drafts for privacy/blocklist and API key entry.
    public var newBlocklistEntry = ""
    public var apiKeyDraft = ""
    /// Keychain account the last key was saved under (never the key itself).
    public private(set) var lastSavedKeyAccount: String?
    public private(set) var lastActionError: String?

    @ObservationIgnored public var onSettingsChange: (@MainActor (FreefallSettings) -> Void)?
    @ObservationIgnored private let secrets: (any SecretStoring)?

    public init(settings: FreefallSettings = .defaults,
                secrets: (any SecretStoring)? = KeychainStore()) {
        self.settings = settings
        self.secrets = secrets
        selectedBackendID = settings.activeBackendID
    }

    private func mutate(_ change: (inout FreefallSettings) -> Void) {
        var updated = settings
        change(&updated)
        settings = updated
        lastActionError = nil
        onSettingsChange?(updated)
    }

    private func recordFailure(_ error: SettingsValidationError) {
        lastActionError = error.description
    }

    // MARK: backends

    public var editingBackend: BackendConfig? {
        settings.backends.first { $0.id == selectedBackendID } ?? settings.activeBackend
    }

    public func selectForEditing(id: String) {
        guard settings.backends.contains(where: { $0.id == id }) else { return }
        selectedBackendID = id
    }

    /// Marks a backend as the one the agent uses.
    public func activateBackend(id: String) {
        guard settings.backends.contains(where: { $0.id == id }) else {
            recordFailure(.unknownBackend)
            return
        }
        mutate { $0.activeBackendID = id }
        selectedBackendID = id
    }

    public func setModel(_ model: String, forBackend id: String) {
        mutate { s in
            guard let i = s.backends.firstIndex(where: { $0.id == id }) else { return }
            s.backends[i].model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public func setBaseURL(_ baseURL: String, forBackend id: String) {
        mutate { s in
            guard let i = s.backends.firstIndex(where: { $0.id == id }) else { return }
            s.backends[i].baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
    }

    public func setEffort(_ effort: String, forBackend id: String) {
        mutate { s in
            guard let i = s.backends.firstIndex(where: { $0.id == id }) else { return }
            s.backends[i].effort = effort.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
    }

    /// Splits the string on whitespace into the command argument array.
    public func setCommand(_ command: String, forBackend id: String) {
        let parts = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        mutate { s in
            guard let i = s.backends.firstIndex(where: { $0.id == id }) else { return }
            s.backends[i].command = parts
        }
    }

    /// Adds a custom ACP entry (`type: acp`) from the form drafts.
    @discardableResult
    public func addCustomACPBackend(name: String, command: String, model: String) throws -> BackendConfig {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !trimmedName.isEmpty else { recordFailure(.nameRequired); throw SettingsValidationError.nameRequired }
        guard !trimmedModel.isEmpty else { recordFailure(.modelRequired); throw SettingsValidationError.modelRequired }
        guard !parts.isEmpty else { recordFailure(.commandRequired); throw SettingsValidationError.commandRequired }
        guard !settings.backends.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame })
        else { recordFailure(.duplicateName); throw SettingsValidationError.duplicateName }
        let backend = BackendConfig(id: "acp-\(UUID().uuidString)", name: trimmedName,
                                    kind: .acp, command: parts, model: trimmedModel)
        mutate { $0.backends.append(backend) }
        selectedBackendID = backend.id
        newACPName = ""; newACPCommand = ""; newACPModel = ""
        return backend
    }

    public func removeBackend(id: String) throws {
        guard settings.backends.contains(where: { $0.id == id }) else {
            recordFailure(.unknownBackend); throw SettingsValidationError.unknownBackend
        }
        guard settings.backends.count > 1 else {
            recordFailure(.cannotRemoveLastBackend); throw SettingsValidationError.cannotRemoveLastBackend
        }
        guard id != settings.activeBackendID else {
            recordFailure(.cannotRemoveActiveBackend); throw SettingsValidationError.cannotRemoveActiveBackend
        }
        mutate { s in
            s.backends.removeAll { $0.id == id }
            if s.hybridSplit.plannerBackendID == id { s.hybridSplit.plannerBackendID = nil }
            if s.hybridSplit.executorBackendID == id { s.hybridSplit.executorBackendID = nil }
        }
        if selectedBackendID == id { selectedBackendID = settings.activeBackendID }
    }

    // MARK: routing & speed

    public func setSpeedProfile(_ profile: SpeedProfile) { mutate { $0.speedProfile = profile } }

    public func setCursorSpeed(_ speed: CursorSpeed) { mutate { $0.cursorSpeed = speed } }

    public func setMaxCaptureDimension(_ dimension: Int) {
        guard Self.allowedCaptureDimensions.contains(dimension) else { return }
        mutate { $0.maxCaptureDimension = dimension }
    }

    // MARK: hybrid split

    public static func hybridIssues(planner: String?, executor: String?) -> [String] {
        var issues: [String] = []
        if planner == nil { issues.append("Choose a planner backend") }
        if executor == nil { issues.append("Choose an executor backend") }
        if let planner, planner == executor { issues.append("Planner and executor must be different backends") }
        return issues
    }

    public var hybridIssues: [String] {
        Self.hybridIssues(planner: settings.hybridSplit.plannerBackendID,
                          executor: settings.hybridSplit.executorBackendID)
    }

    /// Enables the split only when a valid planner/executor pair is configured.
    @discardableResult
    public func setHybridEnabled(_ enabled: Bool) -> Bool {
        guard settings.hybridSplit.enabled != enabled else { return true }
        if enabled, !hybridIssues.isEmpty {
            lastActionError = hybridIssues.joined(separator: ". ")
            return false
        }
        mutate { $0.hybridSplit.enabled = enabled }
        return true
    }

    public func setPlannerBackend(id: String?) { mutate { $0.hybridSplit.plannerBackendID = id } }

    public func setExecutorBackend(id: String?) { mutate { $0.hybridSplit.executorBackendID = id } }

    // MARK: privacy & safety

    @discardableResult
    public func addBlocklistApp(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !settings.privacyBlocklist.contains(trimmed) else { return false }
        mutate { $0.privacyBlocklist.append(trimmed) }
        newBlocklistEntry = ""
        return true
    }

    @discardableResult
    public func removeBlocklistApp(_ name: String) -> Bool {
        guard settings.privacyBlocklist.contains(name) else { return false }
        mutate { $0.privacyBlocklist.removeAll { $0 == name } }
        return true
    }

    public func setAuditLogEnabled(_ enabled: Bool) { mutate { $0.auditLogEnabled = enabled } }

    public func setHotkeyPreset(_ preset: HotkeyPreset) { mutate { $0.hotkey = preset.config } }

    public var selectedHotkeyPreset: HotkeyPreset {
        HotkeyPreset.preset(for: settings.hotkey) ?? .controlSpace
    }

    // MARK: API keys (never kept in settings; only in the secret store)

    /// Keychain account for a direct backend's key; nil for non-direct backends.
    public static func apiKeyAccount(for backend: BackendConfig) -> String? {
        guard backend.kind == .directAPI else { return nil }
        guard let urlString = backend.baseURL,
              let url = URL(string: urlString),
              let host = url.host?.lowercased() else { return KeyProvider.anthropic.account }
        if let known = KeyProvider.forHost(host) { return known.account }
        if host == "anthropic.com" || host.hasSuffix(".anthropic.com") { return KeyProvider.anthropic.account }
        if host == "googleapis.com" || host.hasSuffix(".googleapis.com") { return KeyProvider.gemini.account }
        return host
    }

    public func hasStoredAPIKey(for backend: BackendConfig) -> Bool {
        guard let account = Self.apiKeyAccount(for: backend), let secrets else { return false }
        return ((try? secrets.secret(for: account)) ?? nil)?.isEmpty == false
    }

    /// Saves the key into the secret store and clears the plaintext draft.
    public func saveAPIKey(_ key: String, for backend: BackendConfig) throws {
        guard let account = Self.apiKeyAccount(for: backend) else {
            recordFailure(.notDirectAPIBackend); throw SettingsValidationError.notDirectAPIBackend
        }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { recordFailure(.keyRequired); throw SettingsValidationError.keyRequired }
        guard let secrets else { recordFailure(.noSecretStore); throw SettingsValidationError.noSecretStore }
        try secrets.setSecret(trimmed, for: account)
        apiKeyDraft = ""
        lastSavedKeyAccount = account
        lastActionError = nil
    }

    public func removeAPIKey(for backend: BackendConfig) throws {
        guard let account = Self.apiKeyAccount(for: backend) else {
            recordFailure(.notDirectAPIBackend); throw SettingsValidationError.notDirectAPIBackend
        }
        guard let secrets else { recordFailure(.noSecretStore); throw SettingsValidationError.noSecretStore }
        try secrets.removeSecret(for: account)
        if lastSavedKeyAccount == account { lastSavedKeyAccount = nil }
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Settings view

public enum SettingsTab: String, Sendable, Equatable, CaseIterable, Identifiable {
    case backends, routing, privacy, permissions
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .backends: return "Backends"
        case .routing: return "Routing & Speed"
        case .privacy: return "Privacy & Safety"
        case .permissions: return "Permissions"
        }
    }

    public var identifier: String { "settings.tab.\(rawValue)" }
}

public struct SettingsView: View {
    public static let windowWidth: CGFloat = 660
    public static let windowHeight: CGFloat = 560

    @Bindable private var viewModel: SettingsViewModel
    private let permissionProvider: any PermissionProviding
    @State private var tab: SettingsTab = .backends
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(viewModel: SettingsViewModel,
                permissionProvider: (any PermissionProviding)? = nil) {
        self.viewModel = viewModel
        self.permissionProvider = permissionProvider ?? SystemPermissionChecker()
    }

    public var body: some View {
        VStack(spacing: 0) {
            tabBar
            Rectangle()
                .fill(FreefallTheme.Colors.hairline)
                .frame(height: 1)

            Group {
                switch tab {
                case .backends: backendsTab
                case .routing: routingTab
                case .privacy: privacyTab
                case .permissions: permissionsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: Self.windowWidth, height: Self.windowHeight)
        .background(FreefallTheme.Colors.surfaceBase)
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("settings.root")
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { item in
                let selected = tab == item
                Button {
                    if reduceMotion {
                        tab = item
                    } else {
                        withAnimation(.easeOut(duration: FreefallTheme.Motion.fastDuration)) {
                            tab = item
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tabIcon(item))
                            .font(.system(size: 11, weight: .semibold))
                        Text(item.title)
                            .font(selected ? FreefallTheme.Typography.controlSemibold : FreefallTheme.Typography.control)
                    }
                    .foregroundStyle(selected ? FreefallTheme.Colors.textPrimary : FreefallTheme.Colors.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(selected ? FreefallTheme.Colors.ghostActive : Color.clear)
                    )
                    .contentShape(Rectangle())
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.tabButton.\(item.rawValue)")
            }
        }
        .padding(.horizontal, FreefallTheme.Spacing.lg)
        .padding(.vertical, FreefallTheme.Spacing.md)
        .frame(maxWidth: .infinity)
        .background(FreefallTheme.Colors.surfaceSubtle)
    }

    private func tabIcon(_ item: SettingsTab) -> String {
        switch item {
        case .backends: return "server.rack"
        case .routing: return "gauge.medium"
        case .privacy: return "hand.raised"
        case .permissions: return "checkmark.shield"
        }
    }

    // MARK: Backends

    private var backendsTab: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                FreefallSectionLabel("Configured")
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                ForEach(viewModel.settings.backends) { backend in
                    backendRow(backend)
                }
                Spacer(minLength: 0)
            }
            .padding(FreefallTheme.Spacing.md)
            .frame(width: 204)
            .frame(maxHeight: .infinity)
            .background(FreefallTheme.Colors.surfaceSubtle)

            Rectangle()
                .fill(FreefallTheme.Colors.hairline)
                .frame(width: 1)

            if let backend = viewModel.editingBackend {
                backendEditor(backend)
            } else {
                Spacer()
            }
        }
        .accessibilityIdentifier("settings.tab.backends")
    }

    private func backendRow(_ backend: BackendConfig) -> some View {
        let isActive = backend.id == viewModel.settings.activeBackendID
        let isEditing = backend.id == viewModel.selectedBackendID
        return Button { viewModel.selectForEditing(id: backend.id) } label: {
            HStack(spacing: FreefallTheme.Spacing.sm) {
                FreefallStatusDot(
                    color: isActive ? FreefallTheme.Colors.accentEmerald : FreefallTheme.Colors.textMuted.opacity(0.4),
                    isActive: isActive,
                    size: 7
                )
                .accessibilityLabel(isActive ? "Active backend" : "Inactive backend")
                .accessibilityIdentifier("settings.backends.active.\(backend.id)")

                Text(backend.name)
                    .font(isEditing ? FreefallTheme.Typography.bodySemibold : FreefallTheme.Typography.body)
                    .foregroundStyle(isEditing ? FreefallTheme.Colors.textPrimary : FreefallTheme.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isEditing ? FreefallTheme.Colors.ghostActive : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.backends.row.\(backend.id)")
    }

    private func backendEditor(_ backend: BackendConfig) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FreefallTheme.Spacing.lg) {
                HStack(alignment: .center, spacing: FreefallTheme.Spacing.sm) {
                    Text(backend.name)
                        .font(FreefallTheme.Typography.heading)
                        .foregroundStyle(FreefallTheme.Colors.textPrimary)
                        .accessibilityIdentifier("settings.backends.editor.title")
                    Spacer()
                    if backend.id != viewModel.settings.activeBackendID {
                        FreefallPillButton(tone: .accent(FreefallTheme.Colors.accentSky), isActive: true) {
                            viewModel.activateBackend(id: backend.id)
                        } label: {
                            Text("Make Active")
                                .font(FreefallTheme.Typography.controlSemibold)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .fixedSize()
                        }
                        .accessibilityIdentifier("settings.backends.activate")
                    } else {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(FreefallTheme.Colors.accentEmerald)
                                .frame(width: 6, height: 6)
                            Text("Active")
                                .font(FreefallTheme.Typography.microSemibold)
                                .foregroundStyle(FreefallTheme.Colors.accentEmerald)
                        }
                        .fixedSize()
                        .accessibilityIdentifier("settings.backends.activeLabel")
                    }
                }

                VStack(alignment: .leading, spacing: FreefallTheme.Spacing.md) {
                    LabeledField("Model") {
                        settingsTextField(
                            placeholder: "Model identifier",
                            text: Binding(
                                get: { backend.model },
                                set: { viewModel.setModel($0, forBackend: backend.id) }
                            )
                        )
                        .accessibilityIdentifier("settings.backends.model")
                    }
                    if backend.kind == .directAPI {
                        LabeledField("Base URL") {
                            settingsTextField(
                                placeholder: "https://api.anthropic.com/v1",
                                text: Binding(
                                    get: { backend.baseURL ?? "" },
                                    set: { viewModel.setBaseURL($0, forBackend: backend.id) }
                                )
                            )
                            .accessibilityIdentifier("settings.backends.baseURL")
                        }
                    } else {
                        LabeledField("Command") {
                            settingsTextField(
                                placeholder: "Executable and arguments",
                                text: Binding(
                                    get: { backend.command.joined(separator: " ") },
                                    set: { viewModel.setCommand($0, forBackend: backend.id) }
                                )
                            )
                            .accessibilityIdentifier("settings.backends.command")
                        }
                    }
                    if backend.kind == .claudeCLI || backend.effort != nil {
                        LabeledField("Effort") {
                            settingsTextField(
                                placeholder: "low, medium, or high",
                                text: Binding(
                                    get: { backend.effort ?? "" },
                                    set: { viewModel.setEffort($0, forBackend: backend.id) }
                                )
                            )
                            .accessibilityIdentifier("settings.backends.effort")
                        }
                    }
                }

                if backend.kind == .directAPI {
                    hairlineDivider
                    apiKeyEditor(backend)
                }

                if viewModel.settings.backends.count > 1 && backend.id != viewModel.settings.activeBackendID {
                    hairlineDivider
                    FreefallPillButton(tone: .destructive) {
                        _ = try? viewModel.removeBackend(id: backend.id)
                    } label: {
                        Text("Remove Backend")
                            .font(FreefallTheme.Typography.controlSemibold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .fixedSize()
                    }
                    .accessibilityIdentifier("settings.backends.remove")
                }

                hairlineDivider
                addACPForm
            }
            .padding(FreefallTheme.Spacing.xl)
        }
    }

    private func apiKeyEditor(_ backend: BackendConfig) -> some View {
        VStack(alignment: .leading, spacing: FreefallTheme.Spacing.sm) {
            HStack {
                FreefallSectionLabel("API Key")
                Spacer()
                if viewModel.hasStoredAPIKey(for: backend) {
                    Text("Key saved in Keychain")
                        .font(FreefallTheme.Typography.microSemibold)
                        .foregroundStyle(FreefallTheme.Colors.accentEmerald)
                        .accessibilityIdentifier("settings.apikey.saved")
                } else {
                    Text("No key stored")
                        .font(FreefallTheme.Typography.micro)
                        .foregroundStyle(FreefallTheme.Colors.textMuted)
                        .accessibilityIdentifier("settings.apikey.missing")
                }
            }
            Text("Stored in the macOS Keychain; never written to the config file and never shown again after saving.")
                .font(FreefallTheme.Typography.control)
                .foregroundStyle(FreefallTheme.Colors.textSecondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: FreefallTheme.Spacing.sm) {
                SecureField(
                    "",
                    text: $viewModel.apiKeyDraft,
                    prompt: Text("Paste API key").foregroundStyle(FreefallTheme.Colors.textMuted)
                )
                .textFieldStyle(.plain)
                .font(FreefallTheme.Typography.body)
                .foregroundStyle(FreefallTheme.Colors.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(inputWellBackground)
                .accessibilityIdentifier("settings.apikey.field")

                FreefallPillButton(
                    tone: .accent(FreefallTheme.Colors.accentSky),
                    isActive: !viewModel.apiKeyDraft.isEmpty,
                    isDisabled: viewModel.apiKeyDraft.isEmpty
                ) {
                    _ = try? viewModel.saveAPIKey(viewModel.apiKeyDraft, for: backend)
                } label: {
                    Text("Save")
                        .font(FreefallTheme.Typography.controlSemibold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .fixedSize()
                }
                .accessibilityIdentifier("settings.apikey.save")

                if viewModel.hasStoredAPIKey(for: backend) {
                    FreefallPillButton(tone: .neutral) {
                        _ = try? viewModel.removeAPIKey(for: backend)
                    } label: {
                        Text("Remove")
                            .font(FreefallTheme.Typography.control)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .fixedSize()
                    }
                    .accessibilityIdentifier("settings.apikey.remove")
                }
            }
        }
    }

    private var addACPForm: some View {
        let canAdd = !viewModel.newACPName.isEmpty
            && !viewModel.newACPCommand.isEmpty
            && !viewModel.newACPModel.isEmpty

        return VStack(alignment: .leading, spacing: FreefallTheme.Spacing.sm) {
            FreefallSectionLabel("Add Custom ACP Backend")
                .accessibilityIdentifier("settings.acp.title")

            settingsTextField(placeholder: "Name (e.g. my-acp-agent)", text: $viewModel.newACPName)
                .accessibilityIdentifier("settings.acp.name")
            settingsTextField(placeholder: "Command (e.g. my-agent acp --stdio)", text: $viewModel.newACPCommand)
                .accessibilityIdentifier("settings.acp.command")
            settingsTextField(placeholder: "Model", text: $viewModel.newACPModel)
                .accessibilityIdentifier("settings.acp.model")

            HStack {
                Spacer()
                FreefallPillButton(
                    tone: .accent(FreefallTheme.Colors.accentSky),
                    isActive: canAdd,
                    isDisabled: !canAdd
                ) {
                    _ = try? viewModel.addCustomACPBackend(
                        name: viewModel.newACPName,
                        command: viewModel.newACPCommand,
                        model: viewModel.newACPModel
                    )
                } label: {
                    Text("Add ACP Backend")
                        .font(FreefallTheme.Typography.controlSemibold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .fixedSize()
                }
                .accessibilityIdentifier("settings.acp.add")
            }

            if let error = viewModel.lastActionError {
                Text(error)
                    .font(FreefallTheme.Typography.control)
                    .foregroundStyle(FreefallTheme.Colors.accentCoral)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.error")
            }
        }
    }

    // MARK: Routing & Speed

    private var routingTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FreefallTheme.Spacing.lg) {
                LabeledField("Speed Profile") {
                    Picker("Speed Profile", selection: Binding(
                        get: { viewModel.settings.speedProfile },
                        set: { viewModel.setSpeedProfile($0) }
                    )) {
                        ForEach(SpeedProfile.allCases, id: \.self) { profile in
                            Text(speedLabel(profile)).tag(profile)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("settings.routing.speedProfile")
                }

                LabeledField("Cursor Speed") {
                    Picker("Cursor Speed", selection: Binding(
                        get: { viewModel.settings.cursorSpeed },
                        set: { viewModel.setCursorSpeed($0) }
                    )) {
                        ForEach(CursorSpeed.allCases, id: \.self) { speed in
                            Text(speed.rawValue.capitalized).tag(speed)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("settings.routing.cursorSpeed")
                }

                LabeledField("Max Capture Dimension") {
                    Picker("Max Capture Dimension", selection: Binding(
                        get: { viewModel.settings.maxCaptureDimension },
                        set: { viewModel.setMaxCaptureDimension($0) }
                    )) {
                        ForEach(SettingsViewModel.allowedCaptureDimensions, id: \.self) { dim in
                            Text("\(dim) px").tag(dim)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("settings.routing.captureDimension")
                }

                hairlineDivider

                Toggle("Hybrid System 2 / System 1", isOn: Binding(
                    get: { viewModel.settings.hybridSplit.enabled },
                    set: { _ = viewModel.setHybridEnabled($0) }
                ))
                .font(FreefallTheme.Typography.bodySemibold)
                .foregroundStyle(FreefallTheme.Colors.textPrimary)
                .tint(FreefallTheme.Colors.accentIndigo)
                .accessibilityIdentifier("settings.hybrid.enabled")

                LabeledField("Planner backend (System 2)") {
                    Picker("Planner", selection: Binding(
                        get: { viewModel.settings.hybridSplit.plannerBackendID },
                        set: { viewModel.setPlannerBackend(id: $0) }
                    )) {
                        Text("None").tag(String?.none)
                        ForEach(viewModel.settings.backends) { backend in
                            Text(backend.name).tag(String?.some(backend.id))
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("settings.hybrid.planner")
                }

                LabeledField("Executor backend (System 1)") {
                    Picker("Executor", selection: Binding(
                        get: { viewModel.settings.hybridSplit.executorBackendID },
                        set: { viewModel.setExecutorBackend(id: $0) }
                    )) {
                        Text("None").tag(String?.none)
                        ForEach(viewModel.settings.backends) { backend in
                            Text(backend.name).tag(String?.some(backend.id))
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("settings.hybrid.executor")
                }

                ForEach(viewModel.hybridIssues, id: \.self) { issue in
                    Text(issue)
                        .font(FreefallTheme.Typography.control)
                        .foregroundStyle(FreefallTheme.Colors.accentAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.hybrid.issue")
                }
            }
            .padding(FreefallTheme.Spacing.xl)
        }
        .accessibilityIdentifier("settings.tab.routing")
    }

    private func speedLabel(_ profile: SpeedProfile) -> String {
        switch profile {
        case .careful: return "Careful"
        case .default: return "Default"
        case .fastest: return "Fastest"
        }
    }

    // MARK: Privacy & Safety

    private var privacyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FreefallTheme.Spacing.lg) {
                VStack(alignment: .leading, spacing: FreefallTheme.Spacing.xs) {
                    Text("Privacy App Blocklist")
                        .font(FreefallTheme.Typography.heading)
                        .foregroundStyle(FreefallTheme.Colors.textPrimary)
                        .accessibilityIdentifier("settings.blocklist.title")
                    Text("Apps listed here are masked to solid black rectangles before any frame leaves the machine.")
                        .font(FreefallTheme.Typography.control)
                        .foregroundStyle(FreefallTheme.Colors.textSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 0) {
                    ForEach(Array(viewModel.settings.privacyBlocklist.enumerated()), id: \.element) { index, app in
                        if index > 0 {
                            hairlineDivider
                        }
                        HStack {
                            Text(app)
                                .font(FreefallTheme.Typography.body)
                                .foregroundStyle(FreefallTheme.Colors.textPrimary)
                                .accessibilityIdentifier("settings.blocklist.entry.\(app)")
                            Spacer()
                            FreefallPillButton(tone: .neutral) {
                                _ = viewModel.removeBlocklistApp(app)
                            } label: {
                                Text("Remove")
                                    .font(FreefallTheme.Typography.micro)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .fixedSize()
                            }
                            .accessibilityIdentifier("settings.blocklist.remove.\(app)")
                        }
                        .padding(.horizontal, FreefallTheme.Spacing.md)
                        .padding(.vertical, FreefallTheme.Spacing.sm)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: FreefallTheme.Radius.md, style: .continuous)
                        .fill(FreefallTheme.Colors.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: FreefallTheme.Radius.md, style: .continuous)
                                .strokeBorder(FreefallTheme.Colors.hairline, lineWidth: 1)
                        )
                )

                HStack(spacing: FreefallTheme.Spacing.sm) {
                    settingsTextField(placeholder: "App name or bundle id", text: $viewModel.newBlocklistEntry)
                        .accessibilityIdentifier("settings.blocklist.field")

                    FreefallPillButton(
                        tone: .accent(FreefallTheme.Colors.accentSky),
                        isActive: !viewModel.newBlocklistEntry.isEmpty,
                        isDisabled: viewModel.newBlocklistEntry.isEmpty
                    ) {
                        _ = viewModel.addBlocklistApp(viewModel.newBlocklistEntry)
                    } label: {
                        Text("Add")
                            .font(FreefallTheme.Typography.controlSemibold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .fixedSize()
                    }
                    .accessibilityIdentifier("settings.blocklist.add")
                }

                hairlineDivider

                Toggle("Audit Log (text-only action summaries and cost metrics)", isOn: Binding(
                    get: { viewModel.settings.auditLogEnabled },
                    set: { viewModel.setAuditLogEnabled($0) }
                ))
                .font(FreefallTheme.Typography.body)
                .foregroundStyle(FreefallTheme.Colors.textPrimary)
                .tint(FreefallTheme.Colors.accentSky)
                .accessibilityIdentifier("settings.audit.toggle")

                hairlineDivider

                LabeledField("Global Hotkey") {
                    Picker("Global Hotkey", selection: Binding(
                        get: { viewModel.selectedHotkeyPreset },
                        set: { viewModel.setHotkeyPreset($0) }
                    )) {
                        ForEach(HotkeyPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("settings.hotkey")
                }
            }
            .padding(FreefallTheme.Spacing.xl)
        }
        .accessibilityIdentifier("settings.tab.privacy")
    }

    // MARK: Permissions

    private var permissionsTab: some View {
        ScrollView {
            OnboardingView(provider: permissionProvider)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("settings.permissions.onboarding")
        }
        .accessibilityIdentifier("settings.tab.permissions")
    }

    // MARK: Shared field chrome

    private var hairlineDivider: some View {
        Rectangle()
            .fill(FreefallTheme.Colors.hairline)
            .frame(height: 1)
    }

    private var inputWellBackground: some View {
        RoundedRectangle(cornerRadius: FreefallTheme.Radius.md, style: .continuous)
            .fill(FreefallTheme.Colors.surfaceElevated)
            .overlay(
                RoundedRectangle(cornerRadius: FreefallTheme.Radius.md, style: .continuous)
                    .strokeBorder(FreefallTheme.Colors.hairline, lineWidth: 1)
            )
    }

    private func settingsTextField(placeholder: String, text: Binding<String>) -> some View {
        TextField(
            "",
            text: text,
            prompt: Text(placeholder).foregroundStyle(FreefallTheme.Colors.textMuted)
        )
        .textFieldStyle(.plain)
        .font(FreefallTheme.Typography.body)
        .foregroundStyle(FreefallTheme.Colors.textPrimary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(inputWellBackground)
    }
}

/// Label above a control, used across the settings tabs.
private struct LabeledField<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FreefallTheme.Spacing.xs) {
            FreefallSectionLabel(title)
            content
        }
    }
}

// MARK: - Window controller

@MainActor
public final class SettingsWindowController {
    public static let windowSize = NSSize(width: SettingsView.windowWidth, height: SettingsView.windowHeight)

    public let viewModel: SettingsViewModel
    private let window: NSWindow

    public init(viewModel: SettingsViewModel,
                permissionProvider: (any PermissionProviding)? = nil) {
        self.viewModel = viewModel
        let view = SettingsView(viewModel: viewModel, permissionProvider: permissionProvider)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.windowSize.width, height: Self.windowSize.height),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Freefall Settings"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(
            srgbRed: 0x12 / 255.0,
            green: 0x14 / 255.0,
            blue: 0x19 / 255.0,
            alpha: 1
        )
        window.contentView = NSHostingView(rootView: view)
        window.setAccessibilityIdentifier("settings.window")
        window.center()
    }

    public var isVisible: Bool { window.isVisible }

    public func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    public func hide() { window.orderOut(nil) }

    public func toggle() { isVisible ? hide() : show() }
}
