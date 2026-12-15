import Foundation
import FreefallCore

/// Decides which apps and AX nodes must never be exposed to the model or acted upon.
/// Built from the user's privacy blocklist (see `FreefallSettings.privacyBlocklist`).
public struct RedactionPolicy: Sendable, Equatable {
    /// Lowercased, non-empty blocklist entries (bundle IDs and app names).
    public let blocklist: [String]

    /// - Parameter blocklist: bundle IDs and app names from settings.
    public init(blocklist: [String]) {
        self.blocklist = blocklist
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    public init(settings: FreefallSettings) {
        self.init(blocklist: settings.privacyBlocklist)
    }

    /// True when the app is on the privacy blocklist: bundle IDs match exactly
    /// (case-insensitively), app names match by substring (case-insensitively).
    public func isBlocked(app: AppContext) -> Bool {
        if let bundle = app.bundleID?.lowercased(), blocklist.contains(bundle) { return true }
        if let name = app.appName?.lowercased(), blocklist.contains(where: { name.contains($0) }) { return true }
        return false
    }

    /// Variant used to check a `focus_app` target before focusing it.
    public func isBlocked(bundleIDOrName: String) -> Bool {
        isBlocked(app: AppContext(bundleID: bundleIDOrName, appName: bundleIDOrName))
    }

    /// True for `AXSecureTextField` nodes (by role or subrole).
    public func shouldRedactNode(role: String?, subrole: String?) -> Bool {
        let role = role?.lowercased() ?? ""
        let subrole = subrole?.lowercased() ?? ""
        return role == "axsecuretextfield" || subrole.contains("securetextfield")
    }

    /// Value to surface for a node: `nil` for secure nodes (never extract the value),
    /// otherwise the value unchanged.
    public func redactedValue(role: String?, subrole: String?, value: String?) -> String? {
        shouldRedactNode(role: role, subrole: subrole) ? nil : value
    }
}
