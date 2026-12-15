import Foundation

/// Snapshot of the frontmost application at evaluation time.
/// Populated by the perception layer; contains no raw pixels or AX references.
public struct AppContext: Sendable, Equatable, Codable {
    public var bundleID: String?
    public var appName: String?
    public var windowTitle: String?
    public var focusedElementRole: String?
    public var focusedElementIsSecure: Bool

    public init(bundleID: String? = nil, appName: String? = nil, windowTitle: String? = nil,
                focusedElementRole: String? = nil, focusedElementIsSecure: Bool = false) {
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.focusedElementRole = focusedElementRole
        self.focusedElementIsSecure = focusedElementIsSecure
    }

    /// Best-effort human-readable name used in verdict reasons.
    public var displayName: String {
        appName ?? bundleID ?? "unknown"
    }
}

/// Plain-data description of an AX node used as a click target (already redacted).
public struct ElementDescriptor: Sendable, Equatable, Codable {
    public var id: String
    public var role: String
    public var title: String?
    public var value: String?
    public var subrole: String?

    public init(id: String = "", role: String, title: String? = nil, value: String? = nil, subrole: String? = nil) {
        self.id = id
        self.role = role
        self.title = title
        self.value = value
        self.subrole = subrole
    }
}
