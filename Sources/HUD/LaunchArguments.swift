import Foundation

/// Parsed command-line flags for the Freefall executable.
public struct LaunchArguments: Sendable, Equatable {
    public var demoOverlay = false
    public var screenshotOut: String?
    public var snapshotHUD: String?
    public var selfTest = false
    public var fixturePath: String?
    public var mcpStdio = false
    public var benchmark = false
    public var live = false
    /// Human-readable problems; non-empty means the invocation is invalid.
    public var errors: [String] = []

    public init() {}

    /// `arguments` excludes the executable name.
    public static func parse(_ arguments: [String]) -> LaunchArguments {
        var result = LaunchArguments()
        var index = 0
        func value(for flag: String) -> String? {
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
                result.errors.append("\(flag) requires a value")
                return nil
            }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--demo-overlay": result.demoOverlay = true
            case "--self-test": result.selfTest = true
            case "--screenshot-out": if let v = value(for: arg) { result.screenshotOut = v }
            case "--snapshot-hud": if let v = value(for: arg) { result.snapshotHUD = v }
            case "--fixture": if let v = value(for: arg) { result.fixturePath = v }
            case "--mcp-stdio": result.mcpStdio = true
            case "--benchmark": result.benchmark = true
            case "--live": result.live = true
            default: result.errors.append("Unknown argument: \(arg)")
            }
            index += 1
        }
        if result.screenshotOut != nil, !result.demoOverlay {
            result.errors.append("--screenshot-out requires --demo-overlay")
        }
        if result.live, !result.benchmark {
            result.errors.append("--live requires --benchmark")
        }
        return result
    }
}
