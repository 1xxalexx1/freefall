import XCTest
import FreefallCore
import Safety

final class SafetyPolicyEngineTests: XCTestCase {
    private var engine: SafetyPolicyEngine!

    override func setUp() {
        super.setUp()
        engine = makeEngine()
    }

    // MARK: - Blocked: blocklist and authentication prompt apps

    func testAnyActionInBlocklistedAppIsBlocked() {
        for step in [ActionStep.clickElement(id: "e1"), .typeText(text: "hi"), .scroll(dx: 0, dy: 5), .wait(ms: 10)] {
            let verdict = engine.evaluate(step: step, target: nil, app: TestApps.onePassword)
            assertBlocked(verdict)
            XCTAssertFalse(verdict.reasons.isEmpty)
        }
        let keychainWait = engine.evaluate(step: .wait(ms: 10), target: nil, app: TestApps.keychain)
        assertBlocked(keychainWait)
    }

    func testAuthenticationPromptAppsAreBlocked() {
        let securityAgent = AppContext(bundleID: "com.apple.SecurityAgent", appName: "SecurityAgent",
                                       windowTitle: "Enter Password")
        let verdict = engine.evaluate(step: .clickElement(id: "e1"), target: nil, app: securityAgent)
        assertBlocked(verdict)
        let promptApp = AppContext(bundleID: "com.example.thing", appName: "Authentication",
                                   windowTitle: "Sign In")
        assertBlocked(engine.evaluate(step: .typeText(text: "x"), target: nil, app: promptApp))
        assertBlocked(engine.evaluate(step: .typeText(text: "x"), target: nil, app: TestApps.keychain))
    }

    func testFocusAppToBlockedAppIsBlocked() {
        assertBlocked(engine.evaluate(step: .focusApp(bundleIDOrName: "1Password"), target: nil, app: TestApps.safari))
        assertBlocked(engine.evaluate(step: .focusApp(bundleIDOrName: "com.apple.keychainaccess"), target: nil, app: TestApps.safari))
        assertBlocked(engine.evaluate(step: .focusApp(bundleIDOrName: "Keychain Access"), target: nil, app: TestApps.safari))
        assertBlocked(engine.evaluate(step: .focusApp(bundleIDOrName: "com.apple.SecurityAgent"), target: nil, app: TestApps.safari))
        assertSafe(engine.evaluate(step: .focusApp(bundleIDOrName: "System Settings"), target: nil, app: TestApps.safari))
        assertSafe(engine.evaluate(step: .focusApp(bundleIDOrName: "Safari"), target: nil, app: TestApps.safari))
    }

    func testSudoTypingIsBlockedEverywhere() {
        assertBlocked(engine.evaluate(step: .typeText(text: "sudo rm -rf /"), target: nil, app: TestApps.terminal))
        assertBlocked(engine.evaluate(step: .typeText(text: "SUDO apt-get install x"), target: nil, app: TestApps.safari))
        assertBlocked(engine.evaluate(step: .typeText(text: "please run\nsudo ls"), target: nil, app: TestApps.safari))
        // Not a standalone word: must not trip the rule.
        assertSafe(engine.evaluate(step: .typeText(text: "sudoko champion"), target: nil, app: TestApps.safari))
    }

    func testTypingIntoSecureFieldsIsBlocked() {
        let secureFocus = AppContext(bundleID: "com.apple.Safari", appName: "Safari",
                                     windowTitle: "Bank", focusedElementIsSecure: true)
        assertBlocked(engine.evaluate(step: .typeText(text: "hunter2"), target: nil, app: secureFocus))
        let secureRole = AppContext(bundleID: "com.apple.Safari", appName: "Safari",
                                    windowTitle: "Bank", focusedElementRole: "AXSecureTextField")
        assertBlocked(engine.evaluate(step: .typeText(text: "hunter2"), target: nil, app: secureRole))
    }

    func testClickingSecureFieldsIsBlocked() {
        let secureTarget = ElementDescriptor(id: "e1", role: "AXSecureTextField", title: "Password")
        assertBlocked(engine.evaluate(step: .clickElement(id: "e1"), target: secureTarget, app: TestApps.safari))
        assertBlocked(engine.evaluate(step: .clickXY(x: 1, y: 1), target: secureTarget, app: TestApps.safari))
        let secureSubrole = ElementDescriptor(id: "e2", role: "AXTextField", subrole: "AXSecureTextField")
        assertBlocked(engine.evaluate(step: .clickElement(id: "e2"), target: secureSubrole, app: TestApps.safari))
        let secureFocus = AppContext(bundleID: "com.apple.Safari", appName: "Safari", focusedElementIsSecure: true)
        assertBlocked(engine.evaluate(step: .clickXY(x: 1, y: 1), target: nil, app: secureFocus))
    }

    func testSystemSettingsSensitivePanesBlockedForInteraction() {
        for step in [ActionStep.clickElement(id: "e1"), .typeText(text: "x"), .drag(from: .init(x: 0, y: 0), to: .init(x: 1, y: 1))] {
            assertBlocked(engine.evaluate(step: step, target: nil, app: TestApps.settings))
        }
        assertSafe(engine.evaluate(step: .scroll(dx: 0, dy: 10), target: nil, app: TestApps.settings))
        assertSafe(engine.evaluate(step: .wait(ms: 10), target: nil, app: TestApps.settings))

        let passwords = AppContext(bundleID: "com.apple.systemsettings", appName: "System Settings",
                                   windowTitle: "Passwords")
        assertBlocked(engine.evaluate(step: .clickElement(id: "e1"), target: nil, app: passwords))
        let touchID = AppContext(bundleID: "com.apple.systemsettings", appName: "System Settings",
                                 windowTitle: "Touch ID & Password")
        assertBlocked(engine.evaluate(step: .typeText(text: "x"), target: nil, app: touchID))
        let loginPane = AppContext(bundleID: "com.apple.systemsettings", appName: "System Settings",
                                   windowTitle: "Login Items")
        assertBlocked(engine.evaluate(step: .clickElement(id: "e1"), target: nil, app: loginPane))
        let displays = AppContext(bundleID: "com.apple.systemsettings", appName: "System Settings",
                                  windowTitle: "Displays")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: nil, app: displays))
    }

    // MARK: - Confirm: destructive click targets

    func testDestructiveKeywordClicksConfirmHigh() {
        let keywords = ["Send", "Delete", "Remove", "Purchase", "Pay", "Buy", "Submit", "Publish",
                        "Empty Trash", "Erase", "Format", "Transfer", "Uninstall", "Place Order", "Confirm Payment"]
        for keyword in keywords {
            let target = ElementDescriptor(id: "e1", role: "AXButton", title: keyword)
            let verdict = engine.evaluate(step: .clickElement(id: "e1"), target: target, app: TestApps.safari)
            assertConfirm(verdict, .high)
            XCTAssertFalse(verdict.reasons.isEmpty, "expected a reason for \(keyword)")
        }
        // Case-insensitive and mid-title match.
        let lower = ElementDescriptor(id: "e1", role: "AXButton", title: "click SEND now")
        assertConfirm(engine.evaluate(step: .clickElement(id: "e1"), target: lower, app: TestApps.safari), .high)
    }

    func testDestructiveKeywordMatchingIsWordBoundary() {
        let sender = ElementDescriptor(id: "e1", role: "AXButton", title: "Sender")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: sender, app: TestApps.safari))
        let repay = ElementDescriptor(id: "e1", role: "AXButton", title: "Repayment")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: repay, app: TestApps.safari))
        let submission = ElementDescriptor(id: "e1", role: "AXButton", title: "Submissions")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: submission, app: TestApps.safari))
        let deletion = ElementDescriptor(id: "e1", role: "AXButton", title: "Deleted")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: deletion, app: TestApps.safari))
    }

    func testSendButtonInMailAndMessagesConfirms() {
        let send = ElementDescriptor(id: "e1", role: "AXButton", title: "Send")
        assertConfirm(engine.evaluate(step: .clickElement(id: "e1"), target: send, app: TestApps.mail), .high)
        assertConfirm(engine.evaluate(step: .clickElement(id: "e1"), target: send, app: TestApps.messages), .high)
    }

    func testNavigationClicksAreSafe() {
        let next = ElementDescriptor(id: "e1", role: "AXButton", title: "Next")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: next, app: TestApps.safari))
        let cancel = ElementDescriptor(id: "e1", role: "AXButton", title: "Cancel")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: cancel, app: TestApps.safari))
        let tab = ElementDescriptor(id: "e1", role: "AXTabGroup", title: "General")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: tab, app: TestApps.safari))
        assertSafe(engine.evaluate(step: .clickXY(x: 100, y: 200), target: nil, app: TestApps.safari))
    }

    // MARK: - Confirm: hotkeys

    func testDestructiveHotkeysConfirmHigh() {
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "delete"]), target: nil, app: TestApps.finder), .high)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "backspace"]), target: nil, app: TestApps.finder), .high)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "shift", "delete"]), target: nil, app: TestApps.finder), .high)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "shift", "backspace"]), target: nil, app: TestApps.finder), .high)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["Command", "Backspace"]), target: nil, app: TestApps.safari), .high)
    }

    func testMediumHotkeysConfirmMedium() {
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "q"]), target: nil, app: TestApps.safari), .medium)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "w"]), target: nil, app: TestApps.safari), .medium)
    }

    func testReadOnlyHotkeysAreSafe() {
        for keys in [["cmd", "c"], ["cmd", "l"], ["cmd", "t"], ["cmd", "tab"], ["cmd", "f"]] {
            assertSafe(engine.evaluate(step: .hotkey(keys: keys), target: nil, app: TestApps.safari))
        }
    }

    func testSendHotkeysConfirmInMessagingAppsOnly() {
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "enter"]), target: nil, app: TestApps.mail), .high)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "return"]), target: nil, app: TestApps.mail), .high)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["cmd", "return"]), target: nil, app: TestApps.messages), .high)
        assertSafe(engine.evaluate(step: .hotkey(keys: ["cmd", "return"]), target: nil, app: TestApps.safari))
    }

    // MARK: - Confirm: terminal

    func testTypingIntoTerminalAppsConfirmsHigh() {
        assertConfirm(engine.evaluate(step: .typeText(text: "git status"), target: nil, app: TestApps.terminal), .high)
        assertConfirm(engine.evaluate(step: .typeText(text: "ls"), target: nil, app: TestApps.iterm), .high)
        let ghostty = AppContext(bundleID: "com.mitchellh.ghostty", appName: "Ghostty", windowTitle: "zsh")
        assertConfirm(engine.evaluate(step: .typeText(text: "ls"), target: nil, app: ghostty), .high)
        let warp = AppContext(bundleID: "dev.warp.warp-stable", appName: "Warp", windowTitle: "zsh")
        assertConfirm(engine.evaluate(step: .typeText(text: "ls"), target: nil, app: warp), .high)
        let kitty = AppContext(bundleID: "net.kovidgoyal.kitty", appName: "kitty", windowTitle: "zsh")
        assertConfirm(engine.evaluate(step: .typeText(text: "ls"), target: nil, app: kitty), .high)
        let wezterm = AppContext(bundleID: "com.github.wez.wezterm", appName: "WezTerm", windowTitle: "zsh")
        assertConfirm(engine.evaluate(step: .typeText(text: "ls"), target: nil, app: wezterm), .high)
        assertSafe(engine.evaluate(step: .typeText(text: "hello"), target: nil, app: TestApps.safari))
    }

    func testEnterInTerminalConfirmsHigh() {
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["enter"]), target: nil, app: TestApps.terminal), .high)
        assertConfirm(engine.evaluate(step: .hotkey(keys: ["return"]), target: nil, app: TestApps.terminal), .high)
        assertSafe(engine.evaluate(step: .hotkey(keys: ["enter"]), target: nil, app: TestApps.safari))
    }

    // MARK: - Confirm: financial context

    func testFinancialWindowTitlesConfirmHigh() {
        let checkout = AppContext(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Checkout — Apple Store")
        assertConfirm(engine.evaluate(step: .clickElement(id: "e1"), target: nil, app: checkout), .high)
        assertConfirm(engine.evaluate(step: .typeText(text: "4242"), target: nil, app: checkout), .high)
        let payment = AppContext(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Payment")
        assertConfirm(engine.evaluate(step: .typeText(text: "x"), target: nil, app: payment), .high)
        let bank = AppContext(bundleID: "com.example.bank", appName: "Bank of America",
                              windowTitle: "Bank of America — Accounts")
        assertConfirm(engine.evaluate(step: .clickElement(id: "e1"), target: nil, app: bank), .high)
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: nil, app: TestApps.safari))
    }

    // MARK: - Safe steps

    func testSafeSteps() {
        assertSafe(engine.evaluate(step: .focusApp(bundleIDOrName: "Safari"), target: nil, app: TestApps.finder))
        assertSafe(engine.evaluate(step: .scroll(dx: 0, dy: 100), target: nil, app: TestApps.safari))
        assertSafe(engine.evaluate(step: .wait(ms: 250), target: nil, app: TestApps.safari))
        assertSafe(engine.evaluate(step: .drag(from: .init(x: 0, y: 0), to: .init(x: 10, y: 10)),
                                   target: nil, app: TestApps.safari))
    }

    // MARK: - RiskLevel severity

    func testSeverityOrdering() {
        XCTAssertLessThan(RiskLevel.safe.severity, RiskLevel.confirm(risk: .medium).severity)
        XCTAssertLessThan(RiskLevel.confirm(risk: .medium).severity, RiskLevel.confirm(risk: .high).severity)
        XCTAssertLessThan(RiskLevel.confirm(risk: .high).severity, RiskLevel.blocked(reason: "x").severity)
    }

    // MARK: - Data-driven rules are tunable

    func testRulesCanBeTuned() {
        var rules = SafetyRules()
        rules.destructiveKeywords = ["detonate"]
        rules.terminalBundleIDs = []
        rules.terminalAppNames = []
        let engine = makeEngine(rules: rules)

        let send = ElementDescriptor(id: "e1", role: "AXButton", title: "Send")
        assertSafe(engine.evaluate(step: .clickElement(id: "e1"), target: send, app: TestApps.safari))
        let detonate = ElementDescriptor(id: "e1", role: "AXButton", title: "Detonate")
        assertConfirm(engine.evaluate(step: .clickElement(id: "e1"), target: detonate, app: TestApps.safari), .high)
        assertSafe(engine.evaluate(step: .typeText(text: "ls"), target: nil, app: TestApps.terminal))
    }
}
