import AppKit
import FreefallCore

/// Pure, testable `.app` discovery over a directory listing abstraction (no NSWorkspace, no launching).
public enum AppDiscovery {
    /// Listing of a directory: returns entry names (not paths), or nil if unreadable.
    public typealias Lister = @Sendable (String) -> [String]?

    /// Finds an `.app` bundle path for `query` across `searchDirs` and their 1-level subdirectories.
    /// Priority: exact (case-insensitive) name match, then prefix match (e.g. "Blender" -> "Blender 4.3.app"),
    /// shallow matches before nested ones, higher/later versions first among prefix matches.
    public static func findApp(named query: String, searchDirs: [String], list: Lister) -> String? {
        let wanted = normalize(query)
        guard !wanted.isEmpty else { return nil }
        var exact: String?
        var prefix: [(name: String, path: String)] = []
        for dir in searchDirs {
            guard let entries = list(dir) else { continue }
            var subdirs: [String] = []
            for entry in entries {
                if entry.lowercased().hasSuffix(".app") {
                    let base = normalize(String(entry.dropLast(4)))
                    let path = join(dir, entry)
                    if base == wanted { exact = exact ?? path }
                    else if base.hasPrefix(wanted) { prefix.append((base, path)) }
                } else if !entry.hasPrefix(".") {
                    subdirs.append(entry)
                }
            }
            if exact != nil { break }
            for sub in subdirs {
                let subPath = join(dir, sub)
                guard let inner = list(subPath) else { continue }
                for entry in inner where entry.lowercased().hasSuffix(".app") {
                    let base = normalize(String(entry.dropLast(4)))
                    let path = join(subPath, entry)
                    if base == wanted { exact = exact ?? path }
                    else if base.hasPrefix(wanted) { prefix.append((base, path)) }
                }
                if exact != nil { break }
            }
            if exact != nil { break }
        }
        if let exact { return exact }
        return prefix.sorted { $0.name.compare($1.name, options: .numeric) == .orderedDescending }.first?.path
    }

    private static func normalize(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasSuffix(".app") { t = String(t.dropLast(4)) }
        return t
    }

    private static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }
}

/// Real `AppFocusing` backed by NSWorkspace / NSRunningApplication.
public struct WorkspaceAppFocuser: AppFocusing {
    /// Wait for already-running apps to come frontmost.
    public var timeoutMs: Int
    /// Wait after a cold launch (heavy apps such as Blender take 4–7 s).
    public var coldLaunchTimeoutMs: Int
    public init(timeoutMs: Int = 3000, coldLaunchTimeoutMs: Int = 8000) {
        self.timeoutMs = timeoutMs
        self.coldLaunchTimeoutMs = coldLaunchTimeoutMs
    }

    static let searchDirs = ["/Applications", "/System/Applications", "/Applications/Utilities",
                             "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]

    private func matches(_ app: NSRunningApplication, _ query: String) -> Bool {
        if app.bundleIdentifier == query { return true }
        if let name = app.localizedName, name.caseInsensitiveCompare(query) == .orderedSame { return true }
        if let file = app.bundleURL?.deletingPathExtension().lastPathComponent,
           file.caseInsensitiveCompare(query) == .orderedSame { return true }
        return false
    }

    private func isFrontmost(_ query: String) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return matches(front, query)
    }

    private func appURL(for query: String) -> URL? {
        if query.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) { return url }
        let path = AppDiscovery.findApp(named: query, searchDirs: Self.searchDirs) {
            try? FileManager.default.contentsOfDirectory(atPath: $0)
        }
        return path.map { URL(fileURLWithPath: $0) }
    }

    public func focus(bundleIDOrName query: String) async -> Bool {
        if isFrontmost(query) { return true }
        let wait: Int
        if let running = NSWorkspace.shared.runningApplications.first(where: { matches($0, query) }) {
            running.activate(options: [.activateAllWindows])
            wait = timeoutMs
        } else if let url = appURL(for: query) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config) } catch { return false }
            wait = coldLaunchTimeoutMs
        } else {
            return false
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(wait) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if isFrontmost(query) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isFrontmost(query)
    }

    public func frontmostApp() -> FrontmostApp? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontmostApp(name: app.localizedName ?? app.bundleIdentifier ?? "", bundleID: app.bundleIdentifier)
    }
}
