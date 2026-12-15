import XCTest
import FreefallCore
import Safety

func assertBlocked(_ verdict: SafetyVerdict, file: StaticString = #filePath, line: UInt = #line) {
    guard case .blocked = verdict.level else {
        return XCTFail("expected blocked, got \(verdict.level)", file: file, line: line)
    }
}

func assertConfirm(_ verdict: SafetyVerdict, _ risk: ConfirmationRisk,
                   file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(verdict.level, .confirm(risk: risk), file: file, line: line)
}

func assertSafe(_ verdict: SafetyVerdict, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(verdict.level, .safe, file: file, line: line)
}

enum TestApps {
    static let safari = AppContext(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Apple")
    static let finder = AppContext(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Documents")
    static let terminal = AppContext(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh")
    static let iterm = AppContext(bundleID: "com.googlecode.iterm2", appName: "iTerm2", windowTitle: "zsh")
    static let mail = AppContext(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "New Message")
    static let messages = AppContext(bundleID: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Chat")
    static let settings = AppContext(bundleID: "com.apple.systemsettings", appName: "System Settings",
                                    windowTitle: "Privacy & Security")
    static let onePassword = AppContext(bundleID: "com.1password.1password", appName: "1Password",
                                       windowTitle: "Vault")
    static let keychain = AppContext(bundleID: "com.apple.keychainaccess", appName: "Keychain Access",
                                     windowTitle: "Login")
}

func makeEngine(rules: SafetyRules = SafetyRules()) -> SafetyPolicyEngine {
    SafetyPolicyEngine(rules: rules, redaction: RedactionPolicy(settings: .defaults))
}
