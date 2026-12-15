import Foundation
import FreefallCore

/// Data-driven rule tables for the safety engine.
///
/// All entries are matched case-insensitively. Bundle IDs match exactly (lowercased),
/// app names match by substring, window titles match by substring, destructive keywords
/// match on word boundaries, and hotkeys match in canonical form
/// (see `SafetyRules.canonicalHotkey(_:)`).
public struct SafetyRules: Sendable, Equatable {
    // MARK: Blocked

    /// Bundle IDs of authentication prompt apps that must never be automated.
    public var blockedBundleIDs: Set<String>
    /// Lowercased names of authentication prompt apps (Keychain Access, SecurityAgent, coreauthd).
    public var blockedAppNames: Set<String>
    /// Substrings that mark an app name as an authentication prompt.
    public var blockedNameKeywords: [String]
    /// Standalone word that blocks any type_text containing it.
    public var sudoKeyword: String
    /// Bundle IDs identifying System Settings / System Preferences.
    public var systemSettingsBundleIDs: Set<String>
    /// Name substrings identifying System Settings / System Preferences.
    public var systemSettingsAppNames: [String]
    /// Window-title substrings marking sensitive System Settings panes.
    public var sensitiveSettingsTitleKeywords: [String]

    // MARK: Confirm

    /// Word-boundary keywords marking a click target as destructive/external.
    public var destructiveKeywords: [String]
    public var terminalBundleIDs: Set<String>
    public var terminalAppNames: [String]
    public var messagingBundleIDs: Set<String>
    public var messagingAppNames: [String]
    /// Window-title substrings marking a financial context.
    public var financialTitleKeywords: [String]
    /// Canonical high-risk hotkeys. `cmd+delete` is Cmd+Backspace;
    /// `cmd+shift+delete` is Cmd+Shift+Backspace (Empty Trash).
    public var destructiveHotkeys: Set<String>
    /// Canonical medium-risk hotkeys (quit / close window).
    public var mediumHotkeys: Set<String>
    /// Canonical hotkeys that send a message in messaging apps (Cmd+Return folds to `cmd+enter`).
    public var sendHotkeys: Set<String>
    /// Canonical hotkeys that submit a command in terminal apps.
    public var terminalSubmitHotkeys: Set<String>

    public init(
        blockedBundleIDs: Set<String> = ["com.apple.securityagent", "com.apple.coreauthd"],
        blockedAppNames: Set<String> = ["securityagent", "coreauthd", "keychain access"],
        blockedNameKeywords: [String] = ["authentication"],
        sudoKeyword: String = "sudo",
        systemSettingsBundleIDs: Set<String> = ["com.apple.systemsettings", "com.apple.systempreferences", "com.apple.preferences"],
        systemSettingsAppNames: [String] = ["system settings", "system preferences"],
        sensitiveSettingsTitleKeywords: [String] = ["privacy", "security", "passwords", "login", "touch id"],
        destructiveKeywords: [String] = [
            "send", "delete", "remove", "purchase", "pay", "buy", "submit", "publish",
            "empty trash", "erase", "format", "transfer", "uninstall", "place order", "confirm payment",
        ],
        terminalBundleIDs: Set<String> = [
            "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable",
            "com.github.wez.wezterm", "org.alacritty", "net.kovidgoyal.kitty",
        ],
        terminalAppNames: [String] = ["terminal", "iterm2", "ghostty", "warp", "wezterm", "alacritty", "kitty"],
        messagingBundleIDs: Set<String> = ["com.apple.mail", "com.apple.mobilesms", "com.apple.ichat"],
        messagingAppNames: [String] = ["mail", "messages"],
        financialTitleKeywords: [String] = ["checkout", "payment", "bank"],
        destructiveHotkeys: Set<String> = ["cmd+delete", "cmd+shift+delete"],
        mediumHotkeys: Set<String> = ["cmd+q", "cmd+w"],
        sendHotkeys: Set<String> = ["cmd+enter"],
        terminalSubmitHotkeys: Set<String> = ["enter"]
    ) {
        self.blockedBundleIDs = Set(blockedBundleIDs.map { $0.lowercased() })
        self.blockedAppNames = Set(blockedAppNames.map { $0.lowercased() })
        self.blockedNameKeywords = blockedNameKeywords.map { $0.lowercased() }
        self.sudoKeyword = sudoKeyword.lowercased()
        self.systemSettingsBundleIDs = Set(systemSettingsBundleIDs.map { $0.lowercased() })
        self.systemSettingsAppNames = systemSettingsAppNames.map { $0.lowercased() }
        self.sensitiveSettingsTitleKeywords = sensitiveSettingsTitleKeywords.map { $0.lowercased() }
        self.destructiveKeywords = destructiveKeywords.map { $0.lowercased() }
        self.terminalBundleIDs = Set(terminalBundleIDs.map { $0.lowercased() })
        self.terminalAppNames = terminalAppNames.map { $0.lowercased() }
        self.messagingBundleIDs = Set(messagingBundleIDs.map { $0.lowercased() })
        self.messagingAppNames = messagingAppNames.map { $0.lowercased() }
        self.financialTitleKeywords = financialTitleKeywords.map { $0.lowercased() }
        self.destructiveHotkeys = Set(destructiveHotkeys.map { $0.lowercased() })
        self.mediumHotkeys = Set(mediumHotkeys.map { $0.lowercased() })
        self.sendHotkeys = Set(sendHotkeys.map { $0.lowercased() })
        self.terminalSubmitHotkeys = Set(terminalSubmitHotkeys.map { $0.lowercased() })
    }
}

public extension SafetyRules {
    /// Canonicalizes a hotkey key list: lowercased, alias-folded
    /// (command->cmd, return->enter, backspace->delete, escape->esc), modifiers
    /// sorted first, joined with `+`. E.g. `["Cmd", "Shift", "Backspace"]` -> `"cmd+shift+delete"`.
    static func canonicalHotkey(_ keys: [String]) -> String {
        let modifiers: Set<String> = ["cmd", "ctrl", "opt", "shift", "fn"]
        let mapped: [(key: String, isModifier: Bool)] = keys.map { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let key: String
            switch trimmed {
            case "command", "\u{2318}", "meta": key = "cmd"
            case "control", "ctrl", "\u{2303}": key = "ctrl"
            case "option", "alt", "\u{2325}": key = "opt"
            case "shift", "\u{21E7}": key = "shift"
            case "function", "fn": key = "fn"
            case "return", "\u{21A9}": key = "enter"
            case "backspace", "\u{232B}": key = "delete"
            case "escape", "\u{238B}": key = "esc"
            default: key = trimmed
            }
            return (key, modifiers.contains(key))
        }
        return (mapped.filter(\.isModifier).map(\.key).sorted() + mapped.filter { !$0.isModifier }.map(\.key))
            .joined(separator: "+")
    }

    /// Case-insensitive, word-boundary keyword match.
    static func matchesKeyword(_ keyword: String, in text: String) -> Bool {
        let pattern = "(?i)(^|[^\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: keyword.lowercased())
            + "([^\\p{L}\\p{N}]|$)"
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}

extension SafetyRules {
    func matchesBundle(_ bundleID: String?, _ set: Set<String>) -> Bool {
        guard let bundle = bundleID?.lowercased() else { return false }
        return set.contains(bundle)
    }

    func matchesName(_ name: String?, _ names: [String]) -> Bool {
        guard let name = name?.lowercased() else { return false }
        return names.contains { name.contains($0) }
    }

    func matchesTitle(_ title: String?, _ keywords: [String]) -> Bool {
        guard let title = title?.lowercased() else { return false }
        return keywords.contains { title.contains($0) }
    }

    func isAuthenticationPrompt(app: AppContext) -> Bool {
        if matchesBundle(app.bundleID, blockedBundleIDs) { return true }
        guard let name = app.appName?.lowercased() else { return false }
        return blockedAppNames.contains(name) || blockedNameKeywords.contains { name.contains($0) }
    }

    func isSystemSettings(app: AppContext) -> Bool {
        matchesBundle(app.bundleID, systemSettingsBundleIDs) || matchesName(app.appName, systemSettingsAppNames)
    }

    func hasSensitiveSettingsTitle(app: AppContext) -> Bool {
        matchesTitle(app.windowTitle, sensitiveSettingsTitleKeywords)
    }

    func isTerminal(app: AppContext) -> Bool {
        matchesBundle(app.bundleID, terminalBundleIDs) || matchesName(app.appName, terminalAppNames)
    }

    func isMessaging(app: AppContext) -> Bool {
        matchesBundle(app.bundleID, messagingBundleIDs) || matchesName(app.appName, messagingAppNames)
    }
}
