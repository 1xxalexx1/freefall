import Foundation
import XCTest
@testable import Backends
import FreefallCore
import MCP

final class CLIBackendTests: XCTestCase {

    private static let fakeClaudeScript = #"""
import json, os, stat, sys, base64

argv = sys.argv[1:]
assert "-p" in argv, argv
assert "--input-format" in argv and argv[argv.index("--input-format") + 1] == "stream-json", argv
assert "--output-format" in argv and argv[argv.index("--output-format") + 1] == "stream-json", argv
assert "--verbose" in argv, argv
assert "--include-partial-messages" in argv, argv
assert "--tools" in argv and argv[argv.index("--tools") + 1] == "", argv
assert "--safe-mode" not in argv, argv
assert "--setting-sources" in argv and argv[argv.index("--setting-sources") + 1] == "", argv
assert "--disable-slash-commands" in argv, argv
assert "--no-session-persistence" in argv, argv
assert "--no-chrome" in argv, argv
assert "--strict-mcp-config" in argv, argv
assert "--mcp-config" in argv, argv
mcp_path = argv[argv.index("--mcp-config") + 1]
assert os.path.exists(mcp_path), mcp_path
assert stat.S_IMODE(os.stat(mcp_path).st_mode) == 0o600
assert "--system-prompt" in argv and argv[argv.index("--system-prompt") + 1] == "You are Freefall.", argv
assert "--model" in argv and argv[argv.index("--model") + 1] == "sonnet", argv
assert "--effort" in argv and argv[argv.index("--effort") + 1] == "medium", argv
assert "--permission-mode" in argv and argv[argv.index("--permission-mode") + 1] == "bypassPermissions", argv

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    assert msg["type"] == "user"
    content = msg["message"]["content"]
    assert content[0] == {"type": "text", "text": "Open Safari"}
    assert content[1]["type"] == "image"
    assert content[1]["source"]["type"] == "base64"
    assert content[1]["source"]["media_type"] == "image/jpeg"
    assert base64.b64decode(content[1]["source"]["data"]) == bytes([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])

    send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "Planning..."}}})
    send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "Opening "}}})
    send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "Safari."}}})
    send({
        "type": "assistant",
        "message": {
            "content": [
                {"type": "text", "text": "Opening Safari."},
                {"type": "tool_use", "id": "toolu_1", "name": "desktop_act_batch", "input": {"steps": [{"type": "focus_app", "app": "Safari"}]}},
            ],
            "usage": {"input_tokens": 200, "output_tokens": 60, "cache_read_input_tokens": 50},
        },
    })
    send({
        "type": "result",
        "subtype": "success",
        "is_error": False,
        "usage": {"input_tokens": 200, "output_tokens": 60, "cache_read_input_tokens": 50},
    })
"""#

    func testClaudeStreamJSONStreamingToolsUsageImageAndMCPCleanup() async throws {
        let clock = TickingClock(step: 120)
        let backend = ClaudeStreamJSONBackend(
            id: "claude-test",
            executable: "python3",
            leadingArguments: ["-u", "-c", Self.fakeClaudeScript],
            mcpEndpoint: ACPMCPAttachment(port: 49123, token: "claude-tok", bridgePath: "/tmp/bridge"),
            nowMs: { clock.now() }
        )

        XCTAssertEqual(backend.capabilities.costTier, .subscription)

        try await backend.startSession(config: SessionConfig(systemPrompt: "You are Freefall.", model: "sonnet", effort: "medium"))
        let configURL = await backend.mcpConfigURL
        XCTAssertNotNil(configURL)
        if let configURL {
            XCTAssertTrue(FileManager.default.fileExists(atPath: configURL.path))
        }

        let sink = EventSink()
        let result = try await backend.sendTurn(TurnInput(text: "Open Safari", imageData: jpeg)) {
            await sink.add($0)
        }

        XCTAssertEqual(result.stopReason, .endTurn)
        XCTAssertEqual(result.usage, TokenUsage(input: 200, output: 60, cachedInput: 50))
        XCTAssertEqual(result.latencyMs, 120)
        XCTAssertEqual(result.toolCalls.count, 1)
        XCTAssertEqual(result.toolCalls.first?.id, "toolu_1")
        XCTAssertEqual(result.toolCalls.first?.name, "desktop_act_batch")

        // Streamed text must not be duplicated by the assistant summary message
        let text = await sink.text
        XCTAssertEqual(text, "Opening Safari.")
        let events = await sink.events
        XCTAssertTrue(events.contains(.thinkingDelta("Planning...")))
        XCTAssertTrue(events.contains(.usage(TokenUsage(input: 200, output: 60, cachedInput: 50))))

        let pid = await backend.childPID
        await backend.closeSession()

        let running = await backend.isProcessRunning
        XCTAssertFalse(running)
        if let pid {
            XCTAssertNotEqual(kill(pid, 0), 0)
        }
        if let configURL {
            XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path), "MCP config file must be deleted on closeSession")
        }
    }

    private static let fakeClaudeDefaultEffortScript = #"""
import json, sys

argv = sys.argv[1:]
assert "--safe-mode" not in argv, argv
flags = ["--setting-sources", "--disable-slash-commands", "--no-session-persistence", "--no-chrome"]
ok = all(f in argv for f in flags) and "--effort" in argv and argv[argv.index("--effort") + 1] == "low"
for line in sys.stdin:
    if not line.strip():
        continue
    sys.stdout.write(json.dumps({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "ok" if ok else "bad:" + " ".join(argv)}}}) + "\n")
    sys.stdout.write(json.dumps({"type": "result", "subtype": "success", "is_error": False}) + "\n")
    sys.stdout.flush()
"""#

    func testClaudeDefaultsToLowEffortAndFastFlags() async throws {
        let backend = ClaudeStreamJSONBackend(
            id: "claude-fast",
            executable: "python3",
            leadingArguments: ["-u", "-c", Self.fakeClaudeDefaultEffortScript]
        )
        try await backend.startSession(config: SessionConfig(systemPrompt: "", model: "sonnet"))
        let sink = EventSink()
        _ = try await backend.sendTurn(TurnInput(text: "hi")) { await sink.add($0) }
        let text = await sink.text
        XCTAssertEqual(text, "ok")
        await backend.closeSession()
    }

    private static let fakeClaudeCancelScript = #"""
import json, signal, sys, time

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    text = msg["message"]["content"][0]["text"]
    if text == "hang":
        send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "partial"}}})
        time.sleep(30)
    else:
        send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "recovered"}}})
        send({"type": "result", "subtype": "success", "is_error": False, "usage": {"input_tokens": 10, "output_tokens": 5}})
"""#

    func testClaudeStreamJSONCancelAndWarmRespawn() async throws {
        let backend = ClaudeStreamJSONBackend(
            id: "claude-cancel-test",
            executable: "python3",
            leadingArguments: ["-u", "-c", Self.fakeClaudeCancelScript]
        )

        try await backend.startSession(config: SessionConfig(systemPrompt: "Sys", model: "sonnet"))

        let sink1 = EventSink()
        let task = Task {
            try await backend.sendTurn(TurnInput(text: "hang")) { await sink1.add($0) }
        }
        let started = await sink1.waitFor(timeout: 3) { !$0.isEmpty }
        XCTAssertTrue(started)

        await backend.cancelTurn()
        let cancelled = try await task.value
        XCTAssertEqual(cancelled.stopReason, .cancelled)

        // Next turn should respawn cleanly and succeed
        let sink2 = EventSink()
        let recovered = try await backend.sendTurn(TurnInput(text: "ping")) { await sink2.add($0) }
        XCTAssertEqual(recovered.stopReason, .endTurn)
        let text2 = await sink2.text
        XCTAssertEqual(text2, "recovered")

        await backend.closeSession()
        let running = await backend.isProcessRunning
        XCTAssertFalse(running)
    }

    private static let fakeAgyScript = #"""
import json, sys, base64, time

argv = sys.argv[1:]
assert "-p" in argv, argv
assert "--input-format" in argv and argv[argv.index("--input-format") + 1] == "stream-json", argv
assert "--output-format" in argv and argv[argv.index("--output-format") + 1] == "stream-json", argv
assert "--model" in argv and argv[argv.index("--model") + 1] == "gemini-4-hydrogen", argv
assert "--effort" in argv and argv[argv.index("--effort") + 1] == "high", argv
assert "--disable-slash-commands" in argv, argv
assert "--dangerously-skip-permissions" in argv, argv

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    content = msg["message"]["content"]
    text = content[0]["text"]
    if text == "hang":
        send({"type": "text_delta", "text": "waiting"})
        time.sleep(30)
    else:
        assert len(content) == 2 and content[1]["type"] == "image"
        assert base64.b64decode(content[1]["source"]["data"]) == bytes([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])
        send({"type": "text_delta", "text": "Hello "})
        send({"type": "text_delta", "text": "agy."})
        send({"type": "tool_call", "id": "agy_tc_1", "name": "desktop_observe", "arguments": {"mode": "ax"}})
        send({"type": "result", "subtype": "success", "usage": {"inputTokens": 80, "outputTokens": 20}})
"""#

    func testAgyStreamJSONStreamingToolsUsageCancelAndCleanup() async throws {
        let clock = TickingClock(step: 90)
        let backend = AgyStreamJSONBackend(
            id: "agy-cli-test",
            executable: "python3",
            leadingArguments: ["-u", "-c", Self.fakeAgyScript],
            nowMs: { clock.now() }
        )

        XCTAssertEqual(backend.capabilities.costTier, .subscription)

        try await backend.startSession(config: SessionConfig(systemPrompt: "", model: "gemini-4-hydrogen", effort: "high"))

        let sink = EventSink()
        let result = try await backend.sendTurn(TurnInput(text: "Inspect screen", imageData: jpeg)) {
            await sink.add($0)
        }
        XCTAssertEqual(result.stopReason, .endTurn)
        XCTAssertEqual(result.usage, TokenUsage(input: 80, output: 20, cachedInput: 0))
        XCTAssertEqual(result.latencyMs, 90)
        XCTAssertEqual(result.toolCalls.count, 1)
        XCTAssertEqual(result.toolCalls.first?.name, "desktop_observe")
        let text = await sink.text
        XCTAssertEqual(text, "Hello agy.")

        // Cancel an in-flight turn
        let sinkCancel = EventSink()
        let hangTask = Task {
            try await backend.sendTurn(TurnInput(text: "hang")) { await sinkCancel.add($0) }
        }
        let started = await sinkCancel.waitFor(timeout: 3) { !$0.isEmpty }
        XCTAssertTrue(started)
        await backend.cancelTurn()
        let cancelResult = try await hangTask.value
        XCTAssertEqual(cancelResult.stopReason, .cancelled)

        let pid = await backend.childPID
        await backend.closeSession()
        let running = await backend.isProcessRunning
        XCTAssertFalse(running)
        if let pid {
            XCTAssertNotEqual(kill(pid, 0), 0)
        }
    }
    // MARK: - Context retention across respawns + transparent retry

    /// Fake claude that remembers nothing across processes, so any recalled context must come
    /// from the backend's injected `<prior_conversation>` recap. argv[1] is a marker-file path
    /// used to crash exactly once on "crash-once".
    private static let fakeClaudeMemoryScript = #"""
import json, os, sys, time

marker = sys.argv[1]

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def reply(text):
    send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": text}}})
    send({"type": "result", "subtype": "success", "is_error": False})

for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    text = msg["message"]["content"][0]["text"]
    has_ctx = "<prior_conversation>" in text and "User: remember the color blue" in text and "Assistant: Blue noted." in text
    if text == "remember the color blue":
        reply("Blue noted.")
    elif text == "hang":
        send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "partial"}}})
        time.sleep(30)
    elif text.endswith("crash-once") and not os.path.exists(marker):
        open(marker, "w").close()
        sys.exit(3)
    else:
        interrupted = "User: hang" in text and "Assistant: partial" in text
        reply(("ctx-ok" if has_ctx else "ctx-missing") + ("+interrupted" if interrupted else "") + " pid=" + str(os.getpid()))
"""#

    private func makeMemoryBackend(marker: String) -> ClaudeStreamJSONBackend {
        ClaudeStreamJSONBackend(
            id: "claude-memory-test",
            executable: "python3",
            leadingArguments: ["-u", "-c", Self.fakeClaudeMemoryScript, marker]
        )
    }

    private func tempMarker() -> String {
        let path = NSTemporaryDirectory() + "freefall-crash-marker-\(UUID().uuidString)"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    func testCancelRespawnInjectsPriorConversationIncludingPartialReply() async throws {
        let backend = makeMemoryBackend(marker: tempMarker())
        try await backend.startSession(config: SessionConfig(systemPrompt: "Sys", model: "sonnet"))

        let sink1 = EventSink()
        let first = try await backend.sendTurn(TurnInput(text: "remember the color blue")) { await sink1.add($0) }
        XCTAssertEqual(first.stopReason, .endTurn)
        let firstText = await sink1.text
        XCTAssertEqual(firstText, "Blue noted.")

        let sinkHang = EventSink()
        let hang = Task { try await backend.sendTurn(TurnInput(text: "hang")) { await sinkHang.add($0) } }
        let started = await sinkHang.waitFor(timeout: 3) { !$0.isEmpty }
        XCTAssertTrue(started)
        let pidBefore = await backend.childPID
        await backend.cancelTurn()
        let cancelled = try await hang.value
        XCTAssertEqual(cancelled.stopReason, .cancelled)

        let sink3 = EventSink()
        let third = try await backend.sendTurn(TurnInput(text: "what color did I say?")) { await sink3.add($0) }
        XCTAssertEqual(third.stopReason, .endTurn)
        let text3 = await sink3.text
        XCTAssertTrue(text3.hasPrefix("ctx-ok+interrupted"), "fresh process must receive turn 1 and the interrupted partial turn, got: \(text3)")
        let pidAfter = await backend.childPID
        XCTAssertNotEqual(pidBefore, pidAfter, "cancel must respawn the child")

        // The recap is only sent to the first turn on a fresh process; the warm child keeps its own context.
        let history = await backend.recentHistory
        XCTAssertEqual(history.count, 3)
        XCTAssertEqual(history.first?.user, "remember the color blue")
        XCTAssertEqual(history.first?.assistant, "Blue noted.")
        XCTAssertEqual(history[1].assistant, "partial")
        XCTAssertEqual(history.last?.user, "what color did I say?")

        await backend.closeSession()
        let cleared = await backend.recentHistory
        XCTAssertTrue(cleared.isEmpty)
    }

    func testUnexpectedChildExitIsRetriedOnceWithPriorConversation() async throws {
        let marker = tempMarker()
        let backend = makeMemoryBackend(marker: marker)
        try await backend.startSession(config: SessionConfig(systemPrompt: "Sys", model: "sonnet"))

        let sink1 = EventSink()
        _ = try await backend.sendTurn(TurnInput(text: "remember the color blue")) { await sink1.add($0) }
        let pidBefore = await backend.childPID

        // Turn 2: the child dies without emitting anything; the backend must respawn, re-inject
        // context, and retry transparently instead of surfacing an error.
        let sink2 = EventSink()
        let second = try await backend.sendTurn(TurnInput(text: "User instruction: crash-once")) { await sink2.add($0) }
        XCTAssertEqual(second.stopReason, .endTurn)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker), "first attempt must have crashed")
        let text2 = await sink2.text
        XCTAssertTrue(text2.hasPrefix("ctx-ok"), "retry must carry turn 1 context, got: \(text2)")
        let pidAfter = await backend.childPID
        XCTAssertNotEqual(pidBefore, pidAfter)

        let history = await backend.recentHistory
        XCTAssertEqual(history.last?.user, "crash-once", "stored user text strips the instruction wrapper")
        await backend.closeSession()
    }

    private static let fakeAlwaysCrashScript = #"""
import sys
for line in sys.stdin:
    if line.strip():
        sys.exit(4)
"""#

    func testPersistentChildExitFailsAfterSingleRetry() async throws {
        let backend = ClaudeStreamJSONBackend(
            id: "claude-crash-test",
            executable: "python3",
            leadingArguments: ["-u", "-c", Self.fakeAlwaysCrashScript]
        )
        try await backend.startSession(config: SessionConfig(systemPrompt: "Sys", model: "sonnet"))
        do {
            _ = try await backend.sendTurn(TurnInput(text: "hi")) { _ in }
            XCTFail("expected transport error after the single retry")
        } catch let error as BackendError {
            guard case .transport = error else { return XCTFail("unexpected error \(error)") }
        }
        await backend.closeSession()
    }

    func testRollingMemoryCapsTurnsTruncatesAndStripsRecaps() {
        var memory = RollingConversationMemory()
        for i in 0..<12 {
            memory.record(user: "turn \(i)", assistant: "reply \(i)")
        }
        XCTAssertEqual(memory.turns.count, 8)
        XCTAssertEqual(memory.turns.first?.user, "turn 4")

        let long = String(repeating: "word ", count: 400)
        memory.record(user: long, assistant: long, toolNames: ["desktop_act_batch", "desktop_act_batch"])
        XCTAssertLessThanOrEqual(memory.turns.last!.user.count, 600)
        XCTAssertLessThanOrEqual(memory.turns.last!.assistant.count, 600)
        XCTAssertTrue(memory.turns.last!.user.hasSuffix("…"))

        let recap = memory.recap() ?? ""
        let wrapped = recap + "\n\nUser instruction: open notes\n\nCurrent screen:\ne1 button \"OK\""
        XCTAssertEqual(RollingConversationMemory.extractUserText(wrapped), "open notes")

        // Tool-result continuations (no user text) fold into the previous exchange.
        var folded = RollingConversationMemory()
        folded.record(user: "open safari", assistant: "")
        folded.record(user: "", assistant: "Done.", toolNames: ["desktop_done"])
        XCTAssertEqual(folded.turns.count, 1)
        XCTAssertEqual(folded.turns[0].assistant, "Done. [used tools: desktop_done]")
    }
}
