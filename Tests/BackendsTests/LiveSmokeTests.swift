import Foundation
import XCTest
@testable import Backends
import FreefallCore

final class LiveSmokeTests: XCTestCase {

    private func requireLiveSmoke() throws {
        guard ProcessInfo.processInfo.environment["FREEFALL_LIVE_SMOKE"] == "1" else {
            throw XCTSkip("Set FREEFALL_LIVE_SMOKE=1 to run live CLI smoke tests")
        }
    }

    func testLiveAgyACPHandshake() async throws {
        try requireLiveSmoke()
        let fallback = NSHomeDirectory() + "/.local/bin/agy"
        guard let agyPath = ExecutableResolver.resolve("agy")
            ?? (FileManager.default.isExecutableFile(atPath: fallback) ? fallback : nil) else {
            throw XCTSkip("agy binary not found in PATH or ~/.local/bin")
        }

        let backend = GenericACPBackend(
            id: "live-agy-acp",
            command: [agyPath, "acp", "--stdio"]
        )
        try await backend.startSession(config: SessionConfig(systemPrompt: "", model: ""))
        let sid = await backend.sessionID
        XCTAssertNotNil(sid)
        XCTAssertFalse(sid?.isEmpty ?? true)

        await backend.closeSession()
        let running = await backend.isProcessRunning
        XCTAssertFalse(running)
    }

    func testLiveClaudeVersionAndSpawn() async throws {
        try requireLiveSmoke()
        let fallback = NSHomeDirectory() + "/.local/bin/claude"
        guard let claudePath = ExecutableResolver.resolve("claude")
            ?? (FileManager.default.isExecutableFile(atPath: fallback) ? fallback : nil) else {
            throw XCTSkip("claude binary not found in PATH or ~/.local/bin")
        }

        let child = try ChildProcess(executable: claudePath, arguments: ["--version"])
        var output: [String] = []
        while let line = await child.nextLine() {
            output.append(line)
        }
        await child.terminate()
        XCTAssertFalse(output.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
