import XCTest
import Foundation
import FreefallCore
import Safety
import Perception
import Control
import Overlay
import MCP
import Backends
import Voice
import Orchestrator

final class OrchestratorE2ETests: XCTestCase {

    // MARK: - Helpers

    private func makeStack(
        observation: Observation,
        handles: [String: ElementHandle] = ["e1": ElementHandle(frameProvider: { Rect(x: 120, y: 160, width: 520, height: 28) })],
        mode: AgentMode = .act,
        speedProfile: SpeedProfile = .default,
        sleeper: any Sleeping = InstantSleeper(),
        confirmationCountdown: TimeInterval = 3.0,
        auditDir: URL? = nil
    ) async -> (
        orchestrator: SessionOrchestrator,
        dispatcher: DesktopToolDispatcher,
        poster: FakeEventPoster,
        focuser: FakeAppFocuser,
        overlayStore: OverlayStore,
        perception: MutablePerceptionProvider,
        elementIndex: LiveElementIndex,
        auditLogger: AuditLogger?
    ) {
        let index = LiveElementIndex()
        index.replace(with: handles)
        let adapter = LiveElementIndexAdapter(index: index, mouseLocationProvider: { Point(x: 10, y: 10) })
        let poster = FakeEventPoster()
        let focuser = FakeAppFocuser(frontmost: FrontmostApp(name: observation.appName ?? "Safari", bundleID: observation.bundleID))
        var execConfig = InputExecutorConfig()
        execConfig.keyIntervalMs = 0
        execConfig.assertionTimeoutMs = 100
        execConfig.assertionPollMs = 10
        execConfig.sleepSliceMs = 5
        let executor = InputExecutor(poster: poster, focuser: focuser, resolver: adapter, sleeper: sleeper, config: execConfig)

        let overlayStore = await MainActor.run { OverlayStore() }
        let safetyEngine = SafetyPolicyEngine(settings: .defaults)
        let gate = ConfirmationGate()
        let perception = MutablePerceptionProvider(observation: observation)

        let dispatcher = DesktopToolDispatcher(
            perception: perception,
            inputExecutor: executor,
            overlayStore: overlayStore,
            safetyEngine: safetyEngine,
            confirmationGate: gate,
            mode: mode,
            speedProfile: speedProfile,
            confirmationCountdown: confirmationCountdown
        )
        let logger = auditDir.map { AuditLogger(directory: $0, enabled: true) }
        let orchestrator = SessionOrchestrator(
            dispatcher: dispatcher,
            auditLogger: logger,
            pricing: .standard
        )
        return (orchestrator, dispatcher, poster, focuser, overlayStore, perception, index, logger)
    }

    private func safariFixtureURL() -> URL {
        // Locate Tests/Fixtures/safari_hn_scenario.json relative to this source file.
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // OrchestratorTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures")
            .appendingPathComponent("safari_hn_scenario.json")
    }

    // MARK: - 1. Safari + Hacker News E2E

    func testSafariHackerNewsE2E() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("freefall-audit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0x03, 0xFF, 0xD9])
        let obs = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Hacker News",
            axText: """
            e1 link "Show HN: Freefall" (120,160,520,28)
            e2 button "Back" (10,10,30,24)
            e3 button "Forward" (45,10,30,24)
            e4 textfield "Search or enter website name" (100,10,400,24)
            e5 button "Reload" (510,10,30,24)
            """,
            interactiveCount: 5,
            frame: MaskedFrame(jpegData: fakeJPEG, width: 800, height: 600)
        )

        let stack = await makeStack(observation: obs, auditDir: tempDir)
        let backend = try FixtureModelBackend(contentsOf: safariFixtureURL())

        try await stack.orchestrator.startSession(
            backend: backend,
            mode: .act,
            speedProfile: .default,
            model: "claude-sonnet-4-5",
            costTierOverride: .api
        )

        let finalSnapshot = await stack.orchestrator.submitUserInstruction(
            "open Safari, search for Hacker News, and open the top post"
        )

        // Completed cleanly with summary
        XCTAssertEqual(finalSnapshot.phase, .completed)
        XCTAssertEqual(finalSnapshot.lastSummary, "Opened Safari, searched for Hacker News, and opened the top post.")

        // Actions executed: focus Safari, cmd+l, typed "hacker news", clicked e1
        XCTAssertEqual(stack.focuser.focusedHistory, ["Safari"])
        XCTAssertEqual(stack.poster.typedText, "hacker news")
        let clickedTopPost = stack.poster.events.contains { event in
            if case .mouseButton(.down, .left, 1, let pt) = event {
                return abs(pt.x - 380) < 1 && abs(pt.y - 174) < 1
            }
            return false
        }
        XCTAssertTrue(clickedTopPost, "Expected click at center of e1 (380, 174)")

        // Overlay updated
        let overlayItems = await MainActor.run { stack.overlayStore.items }
        XCTAssertEqual(overlayItems.count, 1)
        XCTAssertEqual(overlayItems.first?.id, "top-post-box")
        XCTAssertEqual(overlayItems.first?.text, "Top Hacker News post")

        // Cost & latency > 0
        XCTAssertGreaterThan(finalSnapshot.costUSD, 0)
        XCTAssertGreaterThan(finalSnapshot.latencyMs, 0)
        XCTAssertEqual(finalSnapshot.tokensIn, 420 + 510 + 380)
        XCTAssertEqual(finalSnapshot.tokensOut, 85 + 95 + 45)
        XCTAssertEqual(finalSnapshot.cachedTokensIn, 100 + 320 + 300)

        // Privacy: raw image bytes are NEVER retained in dispatcher.lastObservation
        let retainedFrame = await stack.dispatcher.lastObservation?.frame
        XCTAssertNil(retainedFrame)

        // Audit log written with zero image bytes
        let entries = try await stack.auditLogger!.entries()
        XCTAssertEqual(entries.count, 3)
        let jsonl = try String(contentsOf: stack.auditLogger!.jsonlURL, encoding: .utf8)
        XCTAssertFalse(jsonl.contains(fakeJPEG.base64EncodedString()))
        XCTAssertTrue(jsonl.contains("Opened Safari, searched for Hacker News"))
    }

    // MARK: - 2. Mouse-Takeover Pause & Double-Esc Kill Switch

    func testMouseTakeoverAbortsBatchAndDoubleEscClearsOverlay() async throws {
        let obs = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Docs",
            axText: """
            e1 button "One" (10,10,40,20)
            e2 button "Two" (60,10,40,20)
            e3 button "Three" (110,10,40,20)
            e4 button "Four" (160,10,40,20)
            e5 button "Five" (210,10,40,20)
            """,
            interactiveCount: 5
        )
        let sleeper = InstantSleeper(realDelayMs: 15)
        let stack = await makeStack(observation: obs, speedProfile: .fastest, sleeper: sleeper)

        // Pre-populate an overlay so we can verify hardKillSwitch clears it.
        _ = await MainActor.run {
            stack.overlayStore.add([OverlayItem(id: "halo", kind: .cursorHalo, points: [Point(x: 50, y: 50)])])
        }

        // Scenario: 6-step wait batch so humanTakeover can interrupt mid-batch.
        let scenario = FixtureScenario(id: "long-batch", turns: [
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "focus_app", "bundle_id_or_name": "Safari"]),
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "wait", "ms": 40]),
                    ]),
                    "cursor_speed": "instant",
                ])),
                .usage(TokenUsage(input: 100, output: 30)),
            ]),
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Resumed and finished"])),
                .usage(TokenUsage(input: 50, output: 10)),
            ]),
        ])

        let backend = FixtureModelBackend(scenario: scenario)
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest)

        let runTask = Task {
            await stack.orchestrator.submitUserInstruction("run long batch")
        }

        // Wait until acting phase is entered, then trigger humanTakeover mid-batch.
        let reachedActing = await waitUntil {
            await stack.orchestrator.currentSnapshot.phase == .acting
        }
        XCTAssertTrue(reachedActing)
        try? await Task.sleep(for: .milliseconds(25))

        await stack.orchestrator.handleInterrupt(.humanTakeover)
        _ = await runTask.value

        let pausedSnap = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(pausedSnap.phase, .pausedByHuman)
        XCTAssertEqual(pausedSnap.statusText, "Paused — you have control")
        XCTAssertEqual(pausedSnap.pausedReason, "human_takeover")

        let batchResult = await stack.dispatcher.lastBatchResult
        XCTAssertNotNil(batchResult)
        XCTAssertNotNil(batchResult?.failedStep)
        XCTAssertLessThan(batchResult?.completed ?? 6, 6, "Mid-batch takeover must abort before all 6 steps complete")

        // Resume clears pause state
        await stack.orchestrator.resume()
        let resumedSnap = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(resumedSnap.phase, .idle)
        XCTAssertNil(resumedSnap.pausedReason)

        // Hard kill switch clears overlay and resets session
        await stack.orchestrator.handleInterrupt(.hardKillSwitch)
        let killedSnap = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(killedSnap.phase, .idle)
        let remainingOverlays = await MainActor.run { stack.overlayStore.items }
        XCTAssertTrue(remainingOverlays.isEmpty, "Double-Esc hard kill switch must clear all overlays")
    }

    // MARK: - 3. Guide Mode Enforcement

    func testGuideModeEnforcesOverlayOnlyAndRejectsActBatch() async throws {
        let obs = Observation(
            appName: "Preview",
            bundleID: "com.apple.Preview",
            windowTitle: "Report.pdf",
            axText: """
            e1 menubaritem "File" (50,10,40,20)
            e2 menuitem "Export as PDF..." (50,120,160,22)
            e3 button "Zoom In" (300,40,30,24)
            e4 button "Zoom Out" (335,40,30,24)
            e5 button "Markup" (380,40,30,24)
            """,
            interactiveCount: 5
        )
        let stack = await makeStack(observation: obs, mode: .guide)

        let scenario = FixtureScenario(id: "preview-pdf-guide", turns: [
            FixtureTurn(events: [
                .text("Click File -> Export as PDF..."),
                .toolCall(name: DesktopToolName.annotate, arguments: .object([
                    "items": .array([
                        .object([
                            "id": "step1",
                            "kind": "box",
                            "rect": .object(["x": 50, "y": 10, "width": 40, "height": 20]),
                            "text": "1. Open File menu",
                        ]),
                        .object([
                            "id": "step2",
                            "kind": "arrow",
                            "points": .array([
                                .object(["x": 120, "y": 80]),
                                .object(["x": 70, "y": 25]),
                            ]),
                            "text": "Choose Export as PDF...",
                        ]),
                    ]),
                    "duration_ms": 8000,
                ])),
                // Rogue desktop_act_batch attempt in Guide Mode — MUST be hard-rejected!
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "click_element", "id": "e1"]),
                    ]),
                ])),
                .usage(TokenUsage(input: 200, output: 60)),
            ]),
            FixtureTurn(expectContains: "Guide mode is active", events: [
                .toolCall(name: DesktopToolName.done, arguments: .object([
                    "summary": "Highlighted File -> Export as PDF in Preview.",
                ])),
                .usage(TokenUsage(input: 150, output: 25)),
            ]),
        ])

        let backend = FixtureModelBackend(scenario: scenario)
        try await stack.orchestrator.startSession(backend: backend, mode: .guide)

        let snap = await stack.orchestrator.submitUserInstruction("show me how to export a PDF in Preview")
        XCTAssertEqual(snap.phase, .completed)
        XCTAssertEqual(snap.mode, .guide)

        // Overlay annotations emitted
        let items = await MainActor.run { stack.overlayStore.items }
        XCTAssertEqual(items.count, 2)

        // ZERO input events posted
        XCTAssertTrue(stack.poster.events.isEmpty, "Guide mode must NEVER post any input events")
        XCTAssertTrue(stack.focuser.focusedHistory.isEmpty)

        // Direct dispatcher check for isError == true
        let rogueBatch = try ActionBatchRequest(steps: [.clickXY(x: 50, y: 10)])
        let directOut = await stack.dispatcher.executeTool(.actBatch(rogueBatch))
        XCTAssertTrue(directOut.isError)
        XCTAssertEqual(directOut.content.first, .text(DesktopToolDispatcher.guideModeRejectionMessage))
    }

    // MARK: - 4. Safety Gate E2E (Confirm Approve/Deny + Blocked Password Manager)

    func testSafetyGateFinderConfirmAndPasswordManagerBlocked() async throws {
        let finderObs = Observation(
            appName: "Finder",
            bundleID: "com.apple.finder",
            windowTitle: "Desktop",
            axText: """
            e1 button "Delete" (200,150,80,28)
            e2 button "Cancel" (110,150,80,28)
            e3 statictext "old-file.txt" (50,50,120,20)
            e4 button "Back" (10,10,24,24)
            e5 button "Forward" (40,10,24,24)
            """,
            interactiveCount: 5
        )
        let stack = await makeStack(
            observation: finderObs,
            handles: ["e1": ElementHandle(frameProvider: { Rect(x: 200, y: 150, width: 80, height: 28) })],
            confirmationCountdown: 5.0
        )

        // 4a. Cmd+Backspace in Finder triggers .awaitingConfirmation; approving executes it.
        let approveScenario = FixtureScenario(id: "finder-delete-approve", turns: [
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "hotkey", "keys": .array(["cmd", "backspace"])]),
                    ]),
                ])),
                .usage(TokenUsage(input: 100, output: 20)),
            ]),
            FixtureTurn(expectContains: "act_batch ok", events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Deleted file after confirmation"])),
            ]),
        ])

        try await stack.orchestrator.startSession(backend: FixtureModelBackend(scenario: approveScenario))
        let approveTask = Task { await stack.orchestrator.submitUserInstruction("delete selected file") }

        let enteredConfirm = await waitUntil {
            await stack.orchestrator.currentSnapshot.phase == .awaitingConfirmation
        }
        XCTAssertTrue(enteredConfirm)
        let pending = await stack.orchestrator.currentSnapshot.activeConfirmation
        XCTAssertEqual(pending?.risk, .high)

        await stack.orchestrator.resolveConfirmation(approved: true)
        let approvedSnap = await approveTask.value
        XCTAssertEqual(approvedSnap.phase, .completed)
        XCTAssertFalse(stack.poster.events.isEmpty, "Approved Cmd+Backspace should execute key events")

        // 4b. Clicking "Delete" button triggers .awaitingConfirmation; denying aborts with zero events.
        stack.poster.reset()
        let denyScenario = FixtureScenario(id: "finder-delete-deny", turns: [
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "click_element", "id": "e1"]),
                    ]),
                ])),
            ]),
            FixtureTurn(expectContains: "Safety gate rejected batch", events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Aborted delete as requested"])),
            ]),
        ])

        try await stack.orchestrator.startSession(backend: FixtureModelBackend(scenario: denyScenario))
        let denyTask = Task { await stack.orchestrator.submitUserInstruction("click Delete button") }

        let enteredConfirm2 = await waitUntil {
            await stack.orchestrator.currentSnapshot.phase == .awaitingConfirmation
        }
        XCTAssertTrue(enteredConfirm2)
        await stack.orchestrator.resolveConfirmation(approved: false)
        let deniedSnap = await denyTask.value
        XCTAssertEqual(deniedSnap.phase, .completed)
        XCTAssertTrue(stack.poster.events.isEmpty, "Denied Delete click must post zero input events")

        // 4c. Password manager (1Password) step is .blocked immediately without confirmation.
        let onePasswordObs = Observation(
            appName: "1Password",
            bundleID: "com.1password.1password",
            windowTitle: "Vault",
            axText: "",
            interactiveCount: 0,
            redacted: true
        )
        stack.perception.setObservation(onePasswordObs)
        _ = await stack.dispatcher.observeForTurn(mode: .ax)
        let blockedBatch = try ActionBatchRequest(steps: [.clickXY(x: 100, y: 100)])
        let blockedOut = await stack.dispatcher.executeTool(.actBatch(blockedBatch))
        XCTAssertTrue(blockedOut.isError)
        if case .text(let msg) = blockedOut.content.first {
            XCTAssertTrue(msg.contains("Safety policy blocked batch"), "Expected blocked message, got: \(msg)")
        } else {
            XCTFail("Expected text error content")
        }
        XCTAssertTrue(stack.poster.events.isEmpty)
    }

    // MARK: - 5. Voice Barge-In + Voice/Text Interop + Voice Confirmation

    func testVoiceBargeInVoiceTextInteropAndVoiceConfirmation() async throws {
        let obs = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Tabs",
            axText: """
            e1 tab "First Tab" (10,10,100,24)
            e2 tab "Other Tab" (120,10,100,24)
            e3 button "Delete" (240,10,60,24)
            e4 button "Reload" (310,10,30,24)
            e5 textfield "Address" (350,10,200,24)
            """,
            interactiveCount: 5
        )
        let handles: [String: ElementHandle] = [
            "e1": ElementHandle(frameProvider: { Rect(x: 10, y: 10, width: 100, height: 24) }),
            "e2": ElementHandle(frameProvider: { Rect(x: 120, y: 10, width: 100, height: 24) }),
            "e3": ElementHandle(frameProvider: { Rect(x: 240, y: 10, width: 60, height: 24) }),
        ]
        let stack = await makeStack(
            observation: obs,
            handles: handles,
            speedProfile: .fastest,
            sleeper: InstantSleeper(realDelayMs: 15),
            confirmationCountdown: 5.0
        )

        let scenario = FixtureScenario(id: "voice-barge-in", turns: [
            // Turn 1: slow multi-step batch that will be interrupted by voice barge-in.
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "wait", "ms": 40]),
                        .object(["action": "click_element", "id": "e1"]),
                    ]),
                ])),
            ]),
            // Turn 2: barge-in voice transcript "no, click the other tab"
            FixtureTurn(expectContains: "no, click the other tab", events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "click_element", "id": "e2"]),
                    ]),
                ])),
            ]),
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Clicked the other tab"])),
            ]),
            // Turn 4: typed follow-up instruction in the SAME session!
            FixtureTurn(expectContains: "now type hello", events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "type_text", "text": "hello", "submit": false]),
                    ]),
                ])),
            ]),
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Typed hello"])),
            ]),
            // Turn 6: voice confirmation ("cancel" denies Delete, "yes" approves Delete)
            FixtureTurn(expectContains: "delete draft", events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "click_element", "id": "e3"]),
                    ]),
                ])),
            ]),
            FixtureTurn(expectContains: "Safety gate rejected batch", events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Cancelled delete by voice"])),
            ]),
            FixtureTurn(expectContains: "delete for real", events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "click_element", "id": "e3"]),
                    ]),
                ])),
            ]),
            FixtureTurn(expectContains: "act_batch ok", events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Deleted by voice confirmation"])),
            ]),
        ])

        let backend = FixtureModelBackend(scenario: scenario)
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest)

        // Start multi-step action
        let firstTask = Task { await stack.orchestrator.submitUserInstruction("click first tab") }
        let acting = await waitUntil { await stack.orchestrator.currentSnapshot.phase == .acting }
        XCTAssertTrue(acting)

        // Voice barge-in mid-action: speechStarted cancels active batch/turn -> phase .listening
        await stack.orchestrator.handleVoiceEvent(.speechStarted)
        let listeningSnap = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(listeningSnap.phase, .listening)
        _ = await firstTask.value

        // Stable partials must never submit; only the final transcript starts the (single) instruction.
        await stack.orchestrator.handleVoiceEvent(.partialTranscript(text: "no, click", isStable: true))
        await stack.orchestrator.handleVoiceEvent(.partialTranscript(text: "no, click the other tab", isStable: true))
        await stack.orchestrator.handleVoiceEvent(.finalTranscript(text: "no, click the other tab"))
        await stack.orchestrator.waitForActiveTurn()

        let afterVoiceSnap = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(afterVoiceSnap.phase, .completed)
        XCTAssertEqual(afterVoiceSnap.lastSummary, "Clicked the other tab")

        // Follow up with typed text instruction in the SAME session
        let afterTextSnap = await stack.orchestrator.submitUserInstruction("now type hello")
        XCTAssertEqual(afterTextSnap.phase, .completed)
        XCTAssertEqual(stack.poster.typedText, "hello")

        // Voice confirmation: "cancel" denies
        let denyVoiceTask = Task { await stack.orchestrator.submitUserInstruction("delete draft") }
        let awaiting1 = await waitUntil { await stack.orchestrator.currentSnapshot.phase == .awaitingConfirmation }
        XCTAssertTrue(awaiting1)
        await stack.orchestrator.handleVoiceEvent(.finalTranscript(text: "cancel"))
        let deniedVoiceSnap = await denyVoiceTask.value
        XCTAssertEqual(deniedVoiceSnap.lastSummary, "Cancelled delete by voice")

        // Voice confirmation: "yes" approves
        let approveVoiceTask = Task { await stack.orchestrator.submitUserInstruction("delete for real") }
        let awaiting2 = await waitUntil { await stack.orchestrator.currentSnapshot.phase == .awaitingConfirmation }
        XCTAssertTrue(awaiting2)
        await stack.orchestrator.handleVoiceEvent(.finalTranscript(text: "yes, go ahead"))
        let approvedVoiceSnap = await approveVoiceTask.value
        XCTAssertEqual(approvedVoiceSnap.lastSummary, "Deleted by voice confirmation")
    }

    // MARK: - 6. Hybrid S2/S1 Router Tests

    func testHybridSplitRouterHappyPathAndEscalations() async throws {
        let richObs = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Home",
            axText: """
            e1 button "Search" (10,10,60,24)
            e2 button "Home" (80,10,60,24)
            e3 button "Docs" (150,10,60,24)
            e4 button "Blog" (220,10,60,24)
            e5 button "Sign In" (290,10,60,24)
            """,
            interactiveCount: 5
        )
        let opaqueCanvasObs = Observation(
            appName: "Figma",
            bundleID: "com.figma.Desktop",
            windowTitle: "Canvas",
            axText: "e1 button \"Share\" (800,10,60,24)",
            interactiveCount: 1,
            usedCanvasFallback: true
        )

        let stack = await makeStack(
            observation: richObs,
            handles: [
                "e1": ElementHandle(frameProvider: { Rect(x: 10, y: 10, width: 60, height: 24) }),
            ]
        )

        // System 2 (Planner):
        //  Turn 1: emits subgoals JSON -> immediately hands off to System 1!
        //  Turn 2: recovery turn after System 1's act_batch fails (missing element e999)
        //  Turn 3: opaque canvas turn (Figma has <5 AX nodes -> escalated to System 2)
        let plannerScenario = FixtureScenario(id: "s2-planner", turns: [
            FixtureTurn(events: [
                .delay(ms: 6),
                .text("{\"subgoals\": [\"click Search\", \"click missing element\"]}"),
                .usage(TokenUsage(input: 600, output: 120)),
            ], stopReason: .endTurn),
            FixtureTurn(expectContains: "act_batch failed", events: [
                .delay(ms: 6),
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Recovered on System 2"])),
                .usage(TokenUsage(input: 500, output: 80)),
            ]),
            FixtureTurn(expectContains: "Figma", events: [
                .delay(ms: 6),
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Handled opaque canvas on System 2"])),
                .usage(TokenUsage(input: 700, output: 90)),
            ]),
        ])

        // System 1 (Executor):
        //  Turn 1: executes fast AX click on e1 (succeeds)
        //  Turn 2: tries to click missing e999 (assertion/resolution fails -> escalates to System 2!)
        let executorScenario = FixtureScenario(id: "s1-executor", turns: [
            FixtureTurn(expectContains: "click Search", events: [
                .delay(ms: 3),
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "click_element", "id": "e1"]),
                    ]),
                ])),
                .usage(TokenUsage(input: 250, output: 40)),
            ]),
            FixtureTurn(expectContains: "click missing element", events: [
                .delay(ms: 3),
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "click_element", "id": "e999"]),
                    ]),
                ])),
                .usage(TokenUsage(input: 220, output: 35)),
            ]),
        ])

        let planner = FixtureModelBackend(scenario: plannerScenario)
        let executor = FixtureModelBackend(scenario: executorScenario)
        let router = HybridSplitRouter(
            planner: planner,
            executor: executor,
            plannerModel: "claude-sonnet-4-5",
            executorModel: "claude-haiku-4-5",
            policy: SplitRoutingPolicy(maxSystem1Retries: 2, minAXNodesForSystem1: 5),
            pricing: .standard,
            plannerCostTierOverride: .api,
            executorCostTierOverride: .api
        )

        try await stack.orchestrator.startSession(backend: router, mode: .act, speedProfile: .default)

        // Instruction 1: S2 plans -> S1 executes e1 -> S1 fails on e999 -> escalates to S2 -> S2 recovers & finishes!
        let snap1 = await stack.orchestrator.submitUserInstruction("search and open item")
        XCTAssertEqual(snap1.phase, .completed)
        XCTAssertEqual(snap1.lastSummary, "Recovered on System 2")
        XCTAssertTrue(snap1.hybridSplitActive)

        let metricsAfter1 = await router.currentMetrics()
        XCTAssertEqual(metricsAfter1.system2Turns, 2)
        XCTAssertEqual(metricsAfter1.system1Turns, 2)
        XCTAssertGreaterThanOrEqual(metricsAfter1.escalations, 1)
        XCTAssertEqual(metricsAfter1.lastEscalationReason, .assertionFailure)
        XCTAssertGreaterThan(metricsAfter1.system2CostUSD, 0)
        XCTAssertGreaterThan(metricsAfter1.system1CostUSD, 0)
        XCTAssertGreaterThan(metricsAfter1.system2LatencyMs, 0)
        XCTAssertGreaterThan(metricsAfter1.system1LatencyMs, 0)
        XCTAssertEqual(snap1.system2CostUSD, metricsAfter1.system2CostUSD, accuracy: 1e-9)
        XCTAssertEqual(snap1.system1CostUSD, metricsAfter1.system1CostUSD, accuracy: 1e-9)
        XCTAssertEqual(snap1.costUSD, metricsAfter1.totalCostUSD, accuracy: 1e-9)

        // Instruction 2: Opaque canvas (<5 AX nodes) escalates directly to System 2.
        stack.perception.setObservation(opaqueCanvasObs)
        let snap2 = await stack.orchestrator.submitUserInstruction("draw rectangle in Figma")
        XCTAssertEqual(snap2.phase, .completed)
        XCTAssertEqual(snap2.lastSummary, "Handled opaque canvas on System 2")

        let metricsAfter2 = await router.currentMetrics()
        XCTAssertEqual(metricsAfter2.system2Turns, 3)
        XCTAssertEqual(metricsAfter2.system1Turns, 2, "Opaque canvas must stay on System 2, not invoke System 1")
        XCTAssertEqual(metricsAfter2.lastEscalationReason, .opaqueCanvas)
    }

    // MARK: - 7. Speed Profile Chunking & LiveElementIndexAdapter

    func testSpeedProfileChunkingAndLiveElementIndexAdapter() async throws {
        let index = LiveElementIndex()
        let rect = Rect(x: 100, y: 200, width: 80, height: 40)
        index.replace(with: ["e1": ElementHandle(frameProvider: { rect })])

        let adapter = LiveElementIndexAdapter(index: index, mouseLocationProvider: { Point(x: 5, y: 6) })
        XCTAssertEqual(adapter.currentFrame(ofElementID: "e1"), rect)
        XCTAssertTrue(adapter.elementExists(id: "e1"))
        XCTAssertFalse(adapter.elementExists(id: "missing"))
        XCTAssertEqual(adapter.currentMouseLocation(), Point(x: 5, y: 6))

        let obs = Observation(appName: "Notes", bundleID: "com.apple.Notes", interactiveCount: 6)
        let stack = await makeStack(observation: obs, speedProfile: .careful)

        // Careful mode caps batches to 1 step even if 4 steps are requested.
        let batch = try ActionBatchRequest(steps: [
            .typeText(text: "a"),
            .typeText(text: "b"),
            .typeText(text: "c"),
            .typeText(text: "d"),
        ])
        let out = await stack.dispatcher.executeTool(.actBatch(batch))
        XCTAssertFalse(out.isError)
        XCTAssertEqual(stack.poster.typedText, "a", "Careful profile must execute at most 1 step per batch")
    }

    // MARK: - 8. MCP-Driven Backend Regression (No Local Double-Execution)

    func testMCPDrivenEndTurnWithToolCallsDoesNotDoubleExecuteLocally() async throws {
        let obs = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Home",
            axText: """
            e1 button "Search" (10,10,60,24)
            e2 textfield "Address" (80,10,200,24)
            e3 button "Reload" (290,10,24,24)
            e4 button "Back" (320,10,24,24)
            e5 button "Forward" (350,10,24,24)
            """,
            interactiveCount: 5
        )
        let stack = await makeStack(
            observation: obs,
            handles: ["e1": ElementHandle(frameProvider: { Rect(x: 10, y: 10, width: 60, height: 24) })]
        )

        // Simulates an MCP-driven CLI/ACP backend (e.g. GenericACPBackend / ClaudeStreamJSONBackend)
        // that already executed desktop_act_batch out-of-band via MCP and returns stopReason: .endTurn
        // with the tool call included in TurnResult.toolCalls for telemetry.
        let scenario = FixtureScenario(id: "mcp-end-turn-telemetry", turns: [
            FixtureTurn(
                events: [
                    .text("Clicked Search via MCP."),
                    .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                        "steps": .array([
                            .object(["action": "click_element", "id": "e1"]),
                            .object(["action": "type_text", "text": "should-not-reexecute"]),
                        ]),
                    ])),
                    .usage(TokenUsage(input: 300, output: 50)),
                ],
                stopReason: .endTurn
            ),
        ])

        let backend = FixtureModelBackend(scenario: scenario)
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .default)

        let snap = await stack.orchestrator.submitUserInstruction("click Search")
        XCTAssertEqual(snap.phase, .completed)
        XCTAssertEqual(snap.turnCount, 1)
        let turnsReplayed = await backend.turnsReplayed
        XCTAssertEqual(turnsReplayed, 1, "MCP-driven .endTurn must complete in 1 turn without looping")
        XCTAssertTrue(stack.poster.events.isEmpty, "Must not re-execute telemetry toolCalls locally via InputExecutor")
        XCTAssertTrue(stack.focuser.focusedHistory.isEmpty)
        let lastBatch = await stack.dispatcher.lastBatchResult
        XCTAssertNil(lastBatch, "Dispatcher must not execute desktop_act_batch locally on .endTurn")
    }

    // MARK: - Conversation transcript vs. concise pill status

    private final class StreamingTextBackend: ModelBackend, @unchecked Sendable {
        let id = "streaming-text"
        let capabilities = BackendCapabilities(supportsImages: false, supportsToolCalls: true, supportsStreaming: true, costTier: .subscription)
        private(set) var config: SessionConfig?
        func startSession(config: SessionConfig) async throws { self.config = config }
        func sendTurn(_ turn: TurnInput, onEvent: @Sendable (AgentEvent) async -> Void) async throws -> TurnResult {
            await onEvent(.textDelta("I'll focus Blender, "))
            await onEvent(.toolCall(id: "t1", name: "mcp__freefall__desktop_act_batch",
                                    argumentsJSON: #"{"steps":[{"action":"focus_app","bundle_id_or_name":"Blender"},{"action":"type_text","text":"x"}]}"#))
            await onEvent(.textDelta("then type.\nSecond sentence that is much longer than any status pill should ever show to the user in one go."))
            return TurnResult(stopReason: .endTurn)
        }
        func cancelTurn() async {}
        func closeSession() async {}
    }

    func testConversationMessagesCaptureTextAndStepsWhileStatusStaysShort() async throws {
        let obs = Observation(appName: "Safari", bundleID: "com.apple.Safari", windowTitle: "W", axText: "e1 button \"OK\" (1,1,10,10)", interactiveCount: 1, frame: nil)
        let stack = await makeStack(observation: obs)
        let backend = StreamingTextBackend()
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")
        XCTAssertEqual(backend.config?.effort, "low")

        let snap = await stack.orchestrator.submitUserInstruction("focus blender and type")

        XCTAssertEqual(snap.messages.count, 2)
        XCTAssertEqual(snap.messages[0].role, .user)
        XCTAssertEqual(snap.messages[0].text, "focus blender and type")
        XCTAssertEqual(snap.messages[1].role, .assistant)
        XCTAssertTrue(snap.messages[1].text.hasPrefix("I'll focus Blender, then type."))
        XCTAssertEqual(snap.messages[1].steps, ["Focused Blender", "Typed text"])
        XCTAssertFalse(snap.messages[1].isStreaming)
        XCTAssertEqual(snap.streamingAssistantText, "")
        XCTAssertEqual(snap.statusText, "Done")
        XCTAssertLessThanOrEqual(snap.statusText.count, 60)
    }

    func testCarefulSpeedProfileDefaultsToMediumEffortAndExplicitEffortWins() async throws {
        let obs = Observation(appName: "Safari", bundleID: "com.apple.Safari", windowTitle: "W", axText: "", interactiveCount: 0, frame: nil)
        let stack = await makeStack(observation: obs)
        let backend = StreamingTextBackend()
        try await stack.orchestrator.startSession(backend: backend, speedProfile: .careful, model: "m")
        XCTAssertEqual(backend.config?.effort, "medium")
        try await stack.orchestrator.startSession(backend: backend, speedProfile: .careful, model: "m", effort: "high")
        XCTAssertEqual(backend.config?.effort, "high")
    }

    // MARK: - Context retention, voice batching, speech bubbles

    private final class ScriptedBackend: ModelBackend, @unchecked Sendable {
        let id = "scripted"
        let capabilities = BackendCapabilities(supportsImages: false, supportsToolCalls: true, supportsStreaming: true, costTier: .subscription)
        private let lock = NSLock()
        private var _cancels = 0
        private var _inputs: [String] = []
        private let toolCalls: [ToolCall]
        init(toolCalls: [ToolCall] = []) { self.toolCalls = toolCalls }
        var cancelCount: Int { lock.withLock { _cancels } }
        var inputs: [String] { lock.withLock { _inputs } }
        func startSession(config: SessionConfig) async throws {}
        func sendTurn(_ turn: TurnInput, onEvent: @Sendable (AgentEvent) async -> Void) async throws -> TurnResult {
            lock.withLock { _inputs.append(turn.text) }
            if !turn.text.isEmpty, !toolCalls.isEmpty {
                return TurnResult(stopReason: .toolUse, toolCalls: toolCalls)
            }
            return TurnResult(stopReason: .endTurn)
        }
        func cancelTurn() async { lock.withLock { _cancels += 1 } }
        func closeSession() async {}
    }

    private func simpleObservation() -> Observation {
        Observation(appName: "Safari", bundleID: "com.apple.Safari", windowTitle: "W", axText: "e1 button \"OK\" (1,1,10,10)", interactiveCount: 1, frame: nil)
    }

    func testIdleCancelDoesNotKillWarmBackendAndContextSurvivesConsecutiveInstructions() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let backend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")
        await stack.orchestrator.cancelActiveTurn()
        _ = await stack.orchestrator.submitUserInstruction("first")
        await stack.orchestrator.cancelActiveTurn()
        _ = await stack.orchestrator.submitUserInstruction("second")
        await stack.orchestrator.handleVoiceEvent(.speechStarted)
        XCTAssertEqual(backend.cancelCount, 0, "idle cancel / submit / speechStarted must not call backend.cancelTurn()")
        XCTAssertEqual(backend.inputs.count, 2)
    }

    func testInitialObservationIsAXOnly() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let backend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")
        _ = await stack.orchestrator.submitUserInstruction("hi")
        let last = await stack.perception.lastRequest
        XCTAssertEqual(last?.mode, .ax)
    }

    func testVoiceStablePartialsThenFinalSubmitsExactlyOneInstruction() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let backend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")
        await stack.orchestrator.handleVoiceEvent(.speechStarted)
        for p in ["open", "open safari", "open safari and go to"] {
            await stack.orchestrator.handleVoiceEvent(.partialTranscript(text: p, isStable: true))
        }
        await stack.orchestrator.handleVoiceEvent(.finalTranscript(text: "open safari and go to news"))
        await stack.orchestrator.handleVoiceEvent(.speechEnded)
        await stack.orchestrator.waitForActiveTurn()
        let snap = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(snap.messages.filter { $0.role == .user }.map(\.text), ["open safari and go to news"])
        XCTAssertEqual(backend.inputs.count, 1)
        XCTAssertEqual(backend.cancelCount, 0)
    }

    func testSpeechEndedSubmitsPendingPartialWhenNoFinalArrives() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let backend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")
        await stack.orchestrator.handleVoiceEvent(.partialTranscript(text: "open mail", isStable: true))
        await stack.orchestrator.handleVoiceEvent(.speechEnded)
        await stack.orchestrator.waitForActiveTurn()
        let snap = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(snap.messages.filter { $0.role == .user }.map(\.text), ["open mail"])
    }

    func testDesktopSayEmitsActiveBubbleAndDoneStaysSilent() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let say = ToolCall(id: "s1", name: DesktopToolName.say, argumentsJSON: #"{"message":"On it","duration_ms":1200}"#)
        let backend = ScriptedBackend(toolCalls: [say])
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")
        let snap = await stack.orchestrator.submitUserInstruction("say something")
        XCTAssertEqual(snap.activeBubble?.text, "On it")
        XCTAssertEqual(snap.activeBubble?.durationMs, 1200)

        let done = ToolCall(id: "d1", name: DesktopToolName.done, argumentsJSON: #"{"summary":"All finished"}"#)
        let stack2 = await makeStack(observation: simpleObservation())
        try await stack2.orchestrator.startSession(backend: ScriptedBackend(toolCalls: [done]), mode: .act, speedProfile: .fastest, model: "m")
        let snap2 = await stack2.orchestrator.submitUserInstruction("finish")
        XCTAssertEqual(snap2.lastSummary, "All finished")
        XCTAssertNil(snap2.activeBubble, "desktop_done must NOT auto-emit activeBubble")
    }
    // MARK: - Context survives pause/respawn and backend switches

    /// Stateless fake `claude` stream-json CLI: it only "remembers" what the backend re-injects.
    private static let forgetfulClaudeScript = #"""
import json, sys, time

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def reply(text):
    send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": text}}})
    send({"type": "result", "subtype": "success", "is_error": False})

for line in sys.stdin:
    if not line.strip():
        continue
    text = json.loads(line)["message"]["content"][0]["text"]
    if "User instruction: check my notes" in text and "<prior_conversation>" not in text:
        reply("Checked Notes.")
    elif "User instruction: hang" in text:
        send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "Working on "}}})
        time.sleep(30)
    else:
        ok = "<prior_conversation>" in text and "User: check my notes" in text and "Assistant: Checked Notes." in text
        reply("ctx-ok" if ok else "ctx-missing")
"""#

    func testHumanTakeoverPauseResumeFollowUpKeepsPriorConversation() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let backend = ClaudeStreamJSONBackend(
            id: "claude-forgetful",
            executable: "python3",
            leadingArguments: ["-u", "-c", Self.forgetfulClaudeScript]
        )
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "sonnet")

        let first = await stack.orchestrator.submitUserInstruction("check my notes")
        XCTAssertEqual(first.messages.last?.text, "Checked Notes.")

        let hangTask = Task { await stack.orchestrator.submitUserInstruction("hang") }
        let streaming = await waitUntil(timeoutMs: 5000) {
            await stack.orchestrator.currentSnapshot.streamingAssistantText.contains("Working on")
        }
        XCTAssertTrue(streaming)

        // Mouse move -> human takeover pause (backend child is interrupted and respawned).
        await stack.orchestrator.handleInterrupt(.humanTakeover)
        _ = await hangTask.value
        let paused = await stack.orchestrator.currentSnapshot
        XCTAssertEqual(paused.phase, .pausedByHuman)

        await stack.orchestrator.resume()
        let followUp = await stack.orchestrator.submitUserInstruction("I meant just in general.")
        XCTAssertEqual(followUp.messages.last?.role, .assistant)
        XCTAssertEqual(followUp.messages.last?.text, "ctx-ok", "the respawned backend must still see the earlier exchange")
        XCTAssertTrue(followUp.messages.contains { $0.role == .user && $0.text == "check my notes" })

        await stack.orchestrator.closeSession()
    }

    func testNewBackendInstanceInSameSessionReceivesPriorTurns() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let firstBackend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: firstBackend, mode: .act, speedProfile: .fastest, model: "a")
        _ = await stack.orchestrator.submitUserInstruction("summarize this page")
        XCTAssertFalse(firstBackend.inputs[0].contains("<prior_conversation>"), "nothing to recap on a brand-new conversation")

        // Model switch mid-conversation: the app closes the session and starts a fresh backend.
        await stack.orchestrator.closeSession()
        let secondBackend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: secondBackend, mode: .act, speedProfile: .fastest, model: "b")
        let preserved = await stack.orchestrator.currentSnapshot.messages
        XCTAssertTrue(preserved.contains { $0.role == .user && $0.text == "summarize this page" })

        _ = await stack.orchestrator.submitUserInstruction("I meant just in general.")
        _ = await stack.orchestrator.submitUserInstruction("thanks")
        XCTAssertEqual(secondBackend.inputs.count, 2)
        XCTAssertTrue(secondBackend.inputs[0].hasPrefix("<prior_conversation>"))
        XCTAssertTrue(secondBackend.inputs[0].contains("User: summarize this page"))
        XCTAssertTrue(secondBackend.inputs[0].contains("User instruction: I meant just in general."))
        XCTAssertFalse(secondBackend.inputs[1].contains("<prior_conversation>"), "recap is sent once per new backend")

        await stack.orchestrator.clearConversation()
        let cleared = await stack.orchestrator.currentSnapshot.messages
        XCTAssertTrue(cleared.isEmpty)
    }

    func testPriorTurnsSummaryCapsAndTruncates() {
        var messages: [ConversationMessage] = []
        for i in 0..<12 {
            messages.append(ConversationMessage(role: .user, text: "ask \(i)"))
            messages.append(ConversationMessage(role: .assistant, text: "answer \(i)", steps: i == 11 ? ["Focused Notes"] : []))
        }
        messages.append(ConversationMessage(role: .user, text: String(repeating: "long ", count: 300)))
        let summary = SessionOrchestrator.priorTurnsSummary(messages) ?? ""
        XCTAssertFalse(summary.contains("User: ask 4\n"))
        XCTAssertTrue(summary.contains("User: ask 5"))
        XCTAssertTrue(summary.contains("Assistant: answer 11 [did: Focused Notes]"))
        let longLine = summary.split(separator: "\n").first { $0.hasPrefix("User: long") } ?? ""
        XCTAssertLessThanOrEqual(longLine.count, "User: ".count + 600)
        XCTAssertNil(SessionOrchestrator.priorTurnsSummary([]))
    }

    // MARK: - Speculative Pre-Focus, Direct Fast-Path, and Typed Barge-In Suppression

    private struct StubAudioCapture: AudioFrameCapturing {
        func start() throws -> AsyncStream<[Float]> {
            AsyncStream { _ in }
        }
        func stop() {}
    }

    private struct StubSpeechTranscriber: SpeechTranscribing {
        func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk> {
            AsyncStream { _ in }
        }
        func appendAudio(_ samples: [Float]) async {}
        func finishAudio() async {}
        func utteranceEnded() async {}
        func stop() async {}
    }

    func testSpeculativePreFocusFiresDuringPartialTranscriptBeforeFinalArrives() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let backend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")

        await stack.orchestrator.handleVoiceEvent(.speechStarted)
        await stack.orchestrator.handleVoiceEvent(.partialTranscript(text: "can you go open", isStable: false))
        XCTAssertTrue(stack.focuser.focusedHistory.isEmpty)

        // Partial transcript names Blender -> pre-focus MUST fire BEFORE finalTranscript arrives!
        await stack.orchestrator.handleVoiceEvent(.partialTranscript(text: "can you go open blender and uh", isStable: false))
        let prefocused = await waitUntil(timeoutMs: 1000) {
            stack.focuser.focusedHistory == ["Blender"]
        }
        XCTAssertTrue(prefocused, "Speculative pre-focus must fire during partialTranscript before finalTranscript")
        XCTAssertEqual(backend.inputs.count, 0, "LLM must not be invoked during partialTranscript")

        // Further partials in the same utterance must NOT re-focus Blender.
        await stack.orchestrator.handleVoiceEvent(.partialTranscript(text: "can you go open blender and add a cube", isStable: true))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(stack.focuser.focusedHistory, ["Blender"], "Speculative pre-focus must deduplicate per utterance")

        // Final transcript arrives and runs through the LLM (since it has a follow-up clause).
        await stack.orchestrator.handleVoiceEvent(.finalTranscript(text: "can you go open blender and add a cube"))
        await stack.orchestrator.waitForActiveTurn()
        XCTAssertEqual(backend.inputs.count, 1)
    }

    func testDirectFastPathCompletesWithZeroLLMTurnsAndFallsBackWhenAppNotFound() async throws {
        let stack = await makeStack(observation: simpleObservation())
        let backend = ScriptedBackend()
        try await stack.orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest, model: "m")

        // Pure "open Blender" completes via direct fast-path with 0 LLM turns and silent completion.
        let snap = await stack.orchestrator.submitUserInstruction("open Blender")
        XCTAssertEqual(snap.phase, .completed)
        XCTAssertEqual(snap.statusText, "Done")
        XCTAssertEqual(snap.turnCount, 0, "Direct fast-path must use 0 LLM turns")
        XCTAssertEqual(snap.tokensIn, 0)
        XCTAssertEqual(snap.tokensOut, 0)
        XCTAssertNil(snap.activeBubble, "Direct fast-path must finish silently without a speech bubble")
        XCTAssertEqual(backend.inputs.count, 0, "Direct fast-path must not call the LLM")
        XCTAssertEqual(stack.focuser.focusedHistory, ["Blender"])

        // When local focus fails (app not found), fall through seamlessly to the LLM!
        stack.focuser.setFailingApps(["NonExistentApp"])
        let fallbackSnap = await stack.orchestrator.submitUserInstruction("open NonExistentApp")
        XCTAssertEqual(fallbackSnap.phase, .completed)
        XCTAssertEqual(backend.inputs.count, 1, "Failed local focus must fall through to the LLM")
        XCTAssertEqual(fallbackSnap.turnCount, 1)
    }

    func testTypedPromptWhileVoiceIsActiveIsNotCancelledByImmediateAmbientSpeechStarted() async throws {
        let obs = simpleObservation()
        let index = LiveElementIndex()
        let adapter = LiveElementIndexAdapter(index: index, mouseLocationProvider: { Point(x: 10, y: 10) })
        let poster = FakeEventPoster()
        let focuser = FakeAppFocuser(frontmost: FrontmostApp(name: "Safari", bundleID: "com.apple.Safari"))
        let sleeper = InstantSleeper(realDelayMs: 15)
        var execConfig = InputExecutorConfig()
        execConfig.sleepSliceMs = 5
        let executor = InputExecutor(poster: poster, focuser: focuser, resolver: adapter, sleeper: sleeper, config: execConfig)
        let overlayStore = await MainActor.run { OverlayStore() }
        let dispatcher = DesktopToolDispatcher(
            perception: MutablePerceptionProvider(observation: obs),
            inputExecutor: executor,
            overlayStore: overlayStore,
            safetyEngine: SafetyPolicyEngine(settings: .defaults),
            mode: .act,
            speedProfile: .fastest
        )
        let voiceController = VoiceSessionController(
            capture: StubAudioCapture(),
            transcriber: StubSpeechTranscriber()
        )
        try await voiceController.start()
        defer { Task { await voiceController.stop() } }

        let orchestrator = SessionOrchestrator(
            dispatcher: dispatcher,
            voiceController: voiceController
        )

        let scenario = FixtureScenario(id: "typed-with-voice", turns: [
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.actBatch, arguments: .object([
                    "steps": .array([
                        .object(["action": "wait", "ms": 30]),
                        .object(["action": "type_text", "text": "ok", "submit": false]),
                    ]),
                ])),
            ]),
            FixtureTurn(events: [
                .toolCall(name: DesktopToolName.done, arguments: .object(["summary": "Typed ok"])),
            ]),
        ])
        let backend = FixtureModelBackend(scenario: scenario)
        try await orchestrator.startSession(backend: backend, mode: .act, speedProfile: .fastest)

        let typedTask = Task { await orchestrator.submitUserInstruction("type ok in the box") }
        let acting = await waitUntil { await orchestrator.currentSnapshot.phase == .acting }
        XCTAssertTrue(acting)

        // Immediate ambient .speechStarted while voice is active MUST NOT cancel the typed prompt!
        await orchestrator.handleVoiceEvent(.speechStarted)

        let finalSnap = await typedTask.value
        XCTAssertEqual(finalSnap.phase, .completed, "Ambient speechStarted within 1.2s must not cancel typed prompt")
        XCTAssertEqual(poster.typedText, "ok")
        XCTAssertNil(finalSnap.activeBubble)
    }

    func testFocusAppLocallyRefusesBlockedApp() async {
        let obs = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Home",
            axText: "e1 button \"Home\" (10,10,40,20)",
            interactiveCount: 1
        )
        let stack = await makeStack(observation: obs)
        let focusedBlocked = await stack.dispatcher.focusAppLocally("1Password")
        XCTAssertFalse(focusedBlocked, "focusAppLocally must refuse privacy-blocklisted apps")
        XCTAssertTrue(stack.focuser.focusedHistory.isEmpty)

        let focusedAllowed = await stack.dispatcher.focusAppLocally("Safari")
        XCTAssertTrue(focusedAllowed)
        XCTAssertEqual(stack.focuser.focusedHistory, ["Safari"])
    }

    func testSecureTextFieldTagBlocksClickAndTypeInDispatcher() async throws {
        let obs = Observation(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Sign In",
            axText: "e1 textfield \"secure field\" (100,100,200,24) [focused] [secure]",
            interactiveCount: 1
        )
        let stack = await makeStack(observation: obs)
        _ = await stack.dispatcher.observeForTurn(mode: .ax)

        let clickBatch = try ActionBatchRequest(steps: [.clickElement(id: "e1")])
        let clickOut = await stack.dispatcher.executeTool(.actBatch(clickBatch))
        XCTAssertTrue(clickOut.isError)
        if case .text(let msg) = clickOut.content.first {
            XCTAssertTrue(msg.contains("Safety policy blocked"), "Unexpected message: \(msg)")
        } else {
            XCTFail("Expected text content in clickOut")
        }

        let typeBatch = try ActionBatchRequest(steps: [.typeText(text: "secret", submit: false)])
        let typeOut = await stack.dispatcher.executeTool(.actBatch(typeBatch))
        XCTAssertTrue(typeOut.isError)
        if case .text(let msg) = typeOut.content.first {
            XCTAssertTrue(msg.contains("Safety policy blocked"), "Unexpected message: \(msg)")
        } else {
            XCTFail("Expected text content in typeOut")
        }
        XCTAssertTrue(stack.poster.typedText.isEmpty)
    }
}
