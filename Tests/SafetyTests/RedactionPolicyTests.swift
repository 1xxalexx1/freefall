import XCTest
import FreefallCore
import Safety

final class RedactionPolicyTests: XCTestCase {
    func testBlocklistMatchesBundleIDCaseInsensitively() {
        let policy = RedactionPolicy(blocklist: ["com.1password.1password", "Com.Apple.Passwords"])
        XCTAssertTrue(policy.isBlocked(app: AppContext(bundleID: "com.1password.1password")))
        XCTAssertTrue(policy.isBlocked(app: AppContext(bundleID: "COM.APPLE.PASSWORDS")))
        XCTAssertFalse(policy.isBlocked(app: AppContext(bundleID: "com.apple.Safari")))
    }

    func testBlocklistMatchesAppNameBySubstring() {
        let policy = RedactionPolicy(blocklist: ["1Password", "Keychain Access"])
        XCTAssertTrue(policy.isBlocked(app: AppContext(bundleID: "x", appName: "1Password 8")))
        XCTAssertTrue(policy.isBlocked(app: AppContext(bundleID: "x", appName: "keychain access")))
        XCTAssertFalse(policy.isBlocked(app: AppContext(bundleID: "x", appName: "Safari")))
    }

    func testBlocklistIgnoresEmptyEntriesAndWhitespace() {
        let policy = RedactionPolicy(blocklist: ["", "  ", " Bitwarden "])
        XCTAssertTrue(policy.isBlocked(app: AppContext(bundleID: "x", appName: "Bitwarden Desktop")))
        XCTAssertFalse(policy.isBlocked(app: AppContext(bundleID: "x", appName: "Bits")))
    }

    func testInitFromSettings() {
        var settings = FreefallSettings.defaults
        settings.privacyBlocklist = ["MySecretApp"]
        let policy = RedactionPolicy(settings: settings)
        XCTAssertTrue(policy.isBlocked(app: AppContext(bundleID: "x", appName: "MySecretApp")))
        XCTAssertFalse(policy.isBlocked(app: AppContext(bundleID: "x", appName: "Notes")))
    }

    func testIsBlockedBundleIDOrName() {
        let policy = RedactionPolicy(settings: .defaults)
        XCTAssertTrue(policy.isBlocked(bundleIDOrName: "1Password"))
        XCTAssertTrue(policy.isBlocked(bundleIDOrName: "com.apple.keychainaccess"))
        XCTAssertTrue(policy.isBlocked(bundleIDOrName: "Keychain Access"))
        XCTAssertFalse(policy.isBlocked(bundleIDOrName: "Safari"))
        XCTAssertFalse(policy.isBlocked(bundleIDOrName: "System Settings"))
    }

    func testShouldRedactNodeSecureRoles() {
        let policy = RedactionPolicy(blocklist: [])
        XCTAssertTrue(policy.shouldRedactNode(role: "AXSecureTextField", subrole: nil))
        XCTAssertTrue(policy.shouldRedactNode(role: "axsecuretextfield", subrole: nil))
        XCTAssertTrue(policy.shouldRedactNode(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertTrue(policy.shouldRedactNode(role: nil, subrole: "AXSecureTextField"))
        XCTAssertFalse(policy.shouldRedactNode(role: "AXTextField", subrole: "AXTextField"))
        XCTAssertFalse(policy.shouldRedactNode(role: nil, subrole: nil))
        XCTAssertFalse(policy.shouldRedactNode(role: "AXButton", subrole: "AXSearchField"))
    }

    func testRedactedValueHidesSecureValues() {
        let policy = RedactionPolicy(blocklist: [])
        XCTAssertNil(policy.redactedValue(role: "AXSecureTextField", subrole: nil, value: "hunter2"))
        XCTAssertNil(policy.redactedValue(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2"))
        XCTAssertEqual(policy.redactedValue(role: "AXTextField", subrole: nil, value: "hello"), "hello")
        XCTAssertEqual(policy.redactedValue(role: "AXStaticText", subrole: nil, value: "Title"), "Title")
    }
}
