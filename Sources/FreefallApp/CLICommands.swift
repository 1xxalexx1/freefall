import AppKit
import Foundation
import FreefallCore
import Safety
import Perception
import Control
import Overlay
import MCP
import Backends
import Orchestrator
import HUD

/// Non-interactive launch modes that print and exit.
@MainActor
enum CLICommands {
    static func snapshotHUD(directory: String) -> Int32 {
        do {
            let urls = try HUDSnapshotRenderer.renderAllStates(to: URL(fileURLWithPath: directory, isDirectory: true))
            urls.forEach { print($0.path) }
            return 0
        } catch {
            FileHandle.standardError.write(Data("freefall: snapshot failed: \(error)\n".utf8))
            return 1
        }
    }

    /// Prints a JSON report; exit 0 iff every non-permission check passes.
    static func selfTest() -> Int32 {
        _ = NSApplication.shared
        var checks: [[String: Any]] = []
        func record(_ name: String, _ ok: Bool, _ detail: String) {
            checks.append(["name": name, "ok": ok, "detail": detail])
        }

        var settings = FreefallSettings.defaults
        do {
            settings = try SettingsStore().load()
            record("settings.load", true, "backends=\(settings.backends.count) active=\(settings.activeBackendID)")
        } catch {
            record("settings.load", false, "\(error)")
        }

        let overlay = OverlayWindowController(store: OverlayStore())
        overlay.show()
        let overlayPanels = overlay.panelCount
        let clickThrough = overlay.panelInfo().allSatisfy { $0.ignoresMouseEvents && !$0.canBecomeKey }
        overlay.invalidate()
        record("overlay.panels", overlayPanels > 0 && clickThrough,
               "panels=\(overlayPanels) clickThroughAndNonKey=\(clickThrough)")

        let hud = HUDPanelController(state: HUDState())
        let info = hud.panelInfo()
        record("hud.panel", info.canBecomeKey && info.isNonActivating && info.joinsAllSpaces,
               "nonActivating=\(info.isNonActivating) canBecomeKey=\(info.canBecomeKey)")

        let hotkey = GlobalHotkeyManager(config: settings.hotkey)
        do {
            try hotkey.register()
            let registered = hotkey.isRegistered
            hotkey.unregister()
            record("hotkey.register", registered, "keyCode=\(settings.hotkey.keyCode) modifiers=\(settings.hotkey.modifiers)")
        } catch {
            record("hotkey.register", false, "\(error)")
        }

        let permissions = SystemPermissionChecker().allStatuses()
        var permissionReport: [String: String] = [:]
        for (kind, status) in permissions { permissionReport[kind.rawValue] = status.rawValue }

        let passed = checks.allSatisfy { ($0["ok"] as? Bool) == true }
        let report: [String: Any] = ["passed": passed, "checks": checks, "permissions": permissionReport]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        return passed ? 0 : 1
    }

    /// Runs a scripted `FixtureScenario` end-to-end through `SessionOrchestrator` using offline fakes.
    static func runFixture(path: String) async -> Int32 {
        let url = URL(fileURLWithPath: path)
        let backend: FixtureModelBackend
        do {
            backend = try FixtureModelBackend(contentsOf: url)
        } catch {
            FileHandle.standardError.write(Data("freefall: fixture load failed: \(error)\n".utf8))
            return 1
        }

        let poster = CountingOfflineEventPoster()
        let focuser = OfflineAppFocuser()
        let resolver = OfflineElementResolver()
        let sleeper = OfflineInstantSleeper()
        let overlayStore = OverlayStore()

        let observation = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Hacker News",
            axText: """
            e1 link "Show HN: Freefall macOS Agent" (120,160,520,28)
            e2 textfield "Address" (200,40,600,28)
            e3 button "Reload" (160,40,28,28)
            e4 button "Back" (40,40,28,28)
            e5 button "Forward" (76,40,28,28)
            e6 link "Comments" (120,192,100,20)
            """,
            interactiveCount: 6
        )
        let perception = ClosurePerceptionProvider { _, _ in observation }
        let inputExecutor = InputExecutor(poster: poster, focuser: focuser, resolver: resolver, sleeper: sleeper)
        let dispatcher = DesktopToolDispatcher(
            perception: perception,
            inputExecutor: inputExecutor,
            overlayStore: overlayStore,
            safetyEngine: SafetyPolicyEngine(settings: .defaults),
            confirmationGate: ConfirmationGate(),
            mode: .act,
            speedProfile: .default
        )
        let orchestrator = SessionOrchestrator(dispatcher: dispatcher, pricing: .standard)

        let defaultInstruction = "Open Safari, search for Hacker News, and open the top post"
        let instruction: String
        if let expected = backend.scenario.turns.first?.expectContains, !defaultInstruction.contains(expected) {
            instruction = "Execute fixture '\(backend.scenario.id)': \(expected)"
        } else {
            instruction = defaultInstruction
        }

        do {
            try await orchestrator.startSession(
                backend: backend,
                mode: .act,
                speedProfile: .default,
                model: "claude-sonnet-4-5",
                costTierOverride: .api
            )
        } catch {
            FileHandle.standardError.write(Data("freefall: fixture session start failed: \(error)\n".utf8))
            return 1
        }

        let snapshot = await orchestrator.submitUserInstruction(instruction)
        let turns = await backend.turnsReplayed
        await orchestrator.closeSession()

        let actionsExecuted = poster.actionCount + focuser.focusCount
        let summary: [String: Any] = [
            "scenarioId": backend.scenario.id,
            "status": snapshot.phase.rawValue,
            "turns": turns,
            "latencyMs": snapshot.latencyMs,
            "costUSD": snapshot.costUSD,
            "tokensIn": snapshot.tokensIn,
            "tokensOut": snapshot.tokensOut,
            "actionsExecuted": actionsExecuted,
            "summary": snapshot.lastSummary ?? snapshot.statusText,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        return snapshot.phase == .completed ? 0 : 1
    }

    /// Runs the Freefall Desktop MCP server over stdio until EOF.
    static func runMCPStdio() async -> Int32 {
        let server = StdioMCPServer(handler: DesktopMCPHandler(executor: NullDesktopExecutor()))
        await server.run(input: .standardInput, output: .standardOutput)
        return 0
    }

    /// Runs the 5-profile benchmark suite and prints Markdown + fenced JSON.
    static func runBenchmark(live: Bool) async -> Int32 {
        let settings = (try? SettingsStore().load()) ?? .defaults
        let report = await BenchmarkRunner.run(live: live, settings: settings)
        print(report.renderMarkdown())
        return 0
    }
}

// MARK: - Offline Fakes for `--fixture`

private final class CountingOfflineEventPoster: EventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    var actionCount: Int { lock.withLock { _count } }

    func moveMouse(to point: Point) { lock.withLock { _count += 1 } }
    func mouseButton(_ action: ButtonAction, button: MouseButton, clickState: Int, at point: Point) {
        if action == .down { lock.withLock { _count += 1 } }
    }
    func dragMouse(to point: Point, button: MouseButton) { lock.withLock { _count += 1 } }
    func keyEvent(keyCode: UInt16, down: Bool, flags: KeyModifiers, unicode: String?) {
        if down { lock.withLock { _count += 1 } }
    }
    func scroll(dx: Double, dy: Double, at point: Point) { lock.withLock { _count += 1 } }
}

private final class OfflineAppFocuser: AppFocusing, @unchecked Sendable {
    private let lock = NSLock()
    private var _focusCount = 0
    private var _frontmost = FrontmostApp(name: "Safari", bundleID: "com.apple.Safari")

    var focusCount: Int { lock.withLock { _focusCount } }

    func focus(bundleIDOrName: String) async -> Bool {
        lock.withLock {
            _focusCount += 1
            _frontmost = FrontmostApp(name: bundleIDOrName, bundleID: bundleIDOrName)
        }
        return true
    }

    func frontmostApp() -> FrontmostApp? {
        lock.withLock { _frontmost }
    }
}

private struct OfflineElementResolver: Control.AXElementResolving {
    private let frames: [String: Rect] = [
        "e1": Rect(x: 120, y: 160, width: 520, height: 28),
        "e2": Rect(x: 200, y: 40, width: 600, height: 28),
        "e3": Rect(x: 160, y: 40, width: 28, height: 28),
        "e4": Rect(x: 40, y: 40, width: 28, height: 28),
        "e5": Rect(x: 76, y: 40, width: 28, height: 28),
        "e6": Rect(x: 120, y: 192, width: 100, height: 20),
    ]

    func currentFrame(ofElementID id: String) -> Rect? { frames[id] }
    func elementExists(id: String) -> Bool { frames[id] != nil }
    func currentMouseLocation() -> Point { Point(x: 100, y: 100) }
}

private struct OfflineInstantSleeper: Sleeping {
    func sleep(ms: Int) async { await Task.yield() }
    func nowMs() -> Double { 0 }
}
