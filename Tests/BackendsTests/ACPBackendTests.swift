import Foundation
import XCTest
@testable import Backends
import FreefallCore

final class ACPBackendTests: XCTestCase {

    /// Fake ACP server supporting HTTP MCP, inline images, streaming updates, and permission requests.
    private static let richServerScript = #"""
import json, sys, base64

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def recv():
    line = sys.stdin.readline()
    if not line:
        return None
    return json.loads(line)

log = {}
while True:
    msg = recv()
    if msg is None:
        break
    method = msg.get("method")
    mid = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        pv = params.get("protocolVersion")
        assert type(pv) is int and pv == 1, f"protocolVersion must be int 1, got {pv!r} ({type(pv)})"
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "promptCapabilities": {"image": True},
                    "mcpCapabilities": {"http": True},
                },
            },
        })
    elif method == "session/new":
        servers = params.get("mcpServers") or []
        assert len(servers) == 1, f"expected 1 mcpServer, got {servers}"
        srv = servers[0]
        assert srv["type"] == "http", srv
        assert srv["name"] == "freefall-desktop", srv
        assert srv["url"] == "http://127.0.0.1:41234/mcp", srv
        assert srv["headers"] == [{"name": "Authorization", "value": "Bearer tok-secret"}], srv
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "sessionId": "sess-http-1",
                "configOptions": [{"id": "model", "name": "Model"}],
            },
        })
    elif method == "session/set_config_option":
        assert params["sessionId"] == "sess-http-1"
        assert params["configId"] == "model"
        assert params["value"] == "gemini-4-hydrogen"
        send({"jsonrpc": "2.0", "id": mid, "result": {"ok": True}})
    elif method == "session/prompt":
        prompt = params["prompt"]
        assert len(prompt) == 2, prompt
        assert prompt[0] == {"type": "text", "text": "Click the button"}
        assert prompt[1]["type"] == "image"
        assert prompt[1]["mimeType"] == "image/jpeg"
        raw = base64.b64decode(prompt[1]["data"])
        assert raw == bytes([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])

        # Stream thought + text + tool_call + usage
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-http-1",
                "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Inspecting UI."}},
            },
        })
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-http-1",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Clicking "}},
            },
        })
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-http-1",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "now."}},
            },
        })

        # Request permission for desktop_act_batch -> MUST be approved
        send({
            "jsonrpc": "2.0",
            "id": 901,
            "method": "session/request_permission",
            "params": {
                "sessionId": "sess-http-1",
                "toolCall": {"toolCallId": "tc-1", "title": "desktop_act_batch"},
                "options": [
                    {"optionId": "allow_once", "kind": "allow_once", "name": "Allow once"},
                    {"optionId": "reject_once", "kind": "reject_once", "name": "Reject"},
                ],
            },
        })
        perm1 = recv()
        assert perm1["id"] == 901
        assert perm1["result"]["outcome"] == {"outcome": "selected", "optionId": "allow_once"}, perm1

        # Request permission for non-desktop tool -> MUST be rejected
        send({
            "jsonrpc": "2.0",
            "id": 902,
            "method": "session/request_permission",
            "params": {
                "sessionId": "sess-http-1",
                "toolCall": {"toolCallId": "tc-2", "title": "bash_exec"},
                "options": [
                    {"optionId": "allow_once", "kind": "allow_once", "name": "Allow once"},
                    {"optionId": "reject_once", "kind": "reject_once", "name": "Reject"},
                ],
            },
        })
        perm2 = recv()
        assert perm2["id"] == 902
        assert perm2["result"]["outcome"] == {"outcome": "selected", "optionId": "reject_once"}, perm2

        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-http-1",
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tc-1",
                    "name": "desktop_act_batch",
                    "rawInput": {"steps": []},
                },
            },
        })
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-http-1",
                "update": {
                    "sessionUpdate": "usage",
                    "usage": {"inputTokens": 120, "outputTokens": 45, "cachedInputTokens": 30},
                },
            },
        })
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"stopReason": "end_turn"},
        })
"""#

    func testACPHandshakeHTTPMCPInlineImageStreamingAndPermissions() async throws {
        let clock = TickingClock(step: 150)
        let backend = GenericACPBackend(
            id: "acp-http-test",
            command: ["python3", "-u", "-c", Self.richServerScript],
            mcpEndpoint: ACPMCPAttachment(port: 41234, token: "tok-secret", bridgePath: "/usr/local/bin/FreefallMCPBridge"),
            nowMs: { clock.now() }
        )

        XCTAssertEqual(backend.capabilities.costTier, .subscription)

        try await backend.startSession(config: SessionConfig(systemPrompt: "Sys", model: "gemini-4-hydrogen"))
        let inlineImg = await backend.supportsInlineImages
        let httpMCP = await backend.supportsHTTPMCP
        let sid = await backend.sessionID
        XCTAssertTrue(inlineImg)
        XCTAssertTrue(httpMCP)
        XCTAssertEqual(sid, "sess-http-1")

        let sink = EventSink()
        let result = try await backend.sendTurn(TurnInput(text: "Click the button", imageData: jpeg)) {
            await sink.add($0)
        }

        XCTAssertEqual(result.stopReason, .endTurn)
        XCTAssertEqual(result.usage, TokenUsage(input: 120, output: 45, cachedInput: 30))
        XCTAssertEqual(result.latencyMs, 150)
        XCTAssertEqual(result.toolCalls.count, 1)
        XCTAssertEqual(result.toolCalls.first?.name, "desktop_act_batch")

        let text = await sink.text
        XCTAssertEqual(text, "Clicking now.")
        let events = await sink.events
        XCTAssertTrue(events.contains(.thinkingDelta("Inspecting UI.")))
        XCTAssertTrue(events.contains(.usage(TokenUsage(input: 120, output: 45, cachedInput: 30))))

        await backend.closeSession()
        let running = await backend.isProcessRunning
        XCTAssertFalse(running)
    }

    /// Fake ACP server with image=false and mcpCapabilities.http=false.
    /// Verifies stdio bridge MCP config, -32601 on session/set_model, and ephemeral image file creation.
    private static let fallbackServerScript = #"""
import json, os, stat, sys

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    method = msg.get("method")
    mid = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "promptCapabilities": {"image": False},
                    "mcpCapabilities": {"http": False},
                },
            },
        })
    elif method == "session/new":
        servers = params.get("mcpServers") or []
        assert len(servers) == 1, servers
        srv = servers[0]
        assert srv["name"] == "freefall-desktop", srv
        assert srv["command"] == "/tmp/fake-bridge", srv
        assert srv["args"] == ["--url", "http://127.0.0.1:45555/mcp", "--token", "tok-stdio"], srv
        assert srv["env"] == [], srv
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sess-stdio-1"}})
    elif method == "session/set_model":
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "error": {"code": -32601, "message": "Method not found"},
        })
    elif method == "session/prompt":
        prompt = params["prompt"]
        assert len(prompt) == 2, prompt
        assert prompt[1]["type"] == "text"
        text = prompt[1]["text"]
        # Extract /tmp/freefall-frame-...jpg path
        path = text.split(": ", 1)[1].strip()
        assert path.startswith("/tmp/freefall-frame-") and path.endswith(".jpg"), path
        assert os.path.exists(path), f"ephemeral file missing: {path}"
        mode = stat.S_IMODE(os.stat(path).st_mode)
        assert mode == 0o600, f"expected 0600, got {oct(mode)}"
        with open(path, "rb") as f:
            data = f.read()
        assert data == bytes([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])
        # Echo path back as text delta so the Swift test can assert it is deleted after sendTurn returns
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-stdio-1",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": path}},
            },
        })
        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"""#

    func testACPStdioMCPFallbackAndEphemeralImageCleanup() async throws {
        let backend = GenericACPBackend(
            id: "acp-stdio-test",
            command: ["python3", "-u", "-c", Self.fallbackServerScript],
            mcpEndpoint: ACPMCPAttachment(port: 45555, token: "tok-stdio", bridgePath: "/tmp/fake-bridge")
        )

        try await backend.startSession(config: SessionConfig(systemPrompt: "", model: "custom-model"))
        let inlineImg = await backend.supportsInlineImages
        let httpMCP = await backend.supportsHTTPMCP
        XCTAssertFalse(inlineImg)
        XCTAssertFalse(httpMCP)

        let sink = EventSink()
        let result = try await backend.sendTurn(TurnInput(text: "Look at frame", imageData: jpeg)) {
            await sink.add($0)
        }
        XCTAssertEqual(result.stopReason, .endTurn)

        let framePath = await sink.text
        XCTAssertTrue(framePath.hasPrefix("/tmp/freefall-frame-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: framePath), "Ephemeral frame file must be deleted on turn return")

        await backend.closeSession()
    }

    private static let cancelServerScript = #"""
import json, sys

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

pending_prompt_id = None
for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    method = msg.get("method")
    mid = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sess-cancel-1"}})
    elif method == "session/prompt":
        pending_prompt_id = mid
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "sess-cancel-1",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "working..."}},
            },
        })
    elif method == "session/cancel":
        assert params.get("sessionId") == "sess-cancel-1"
        if pending_prompt_id is not None:
            send({"jsonrpc": "2.0", "id": pending_prompt_id, "result": {"stopReason": "cancelled"}})
            pending_prompt_id = None
"""#

    func testACPCancelTurnSendsSessionCancel() async throws {
        let backend = GenericACPBackend(
            id: "acp-cancel-test",
            command: ["python3", "-u", "-c", Self.cancelServerScript]
        )

        try await backend.startSession(config: SessionConfig(systemPrompt: "", model: ""))
        let sink = EventSink()

        let turnTask = Task {
            try await backend.sendTurn(TurnInput(text: "Start slow work")) { await sink.add($0) }
        }

        let gotChunk = await sink.waitFor(timeout: 3) { !$0.isEmpty }
        XCTAssertTrue(gotChunk)

        await backend.cancelTurn()
        let result = try await turnTask.value
        XCTAssertEqual(result.stopReason, .cancelled)

        await backend.closeSession()
    }

    private static let stubbornServerScript = #"""
import json, signal, sys, time

signal.signal(signal.SIGTERM, signal.SIG_IGN)

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    if not line.strip():
        continue
    msg = json.loads(line)
    method = msg.get("method")
    mid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sess-stubborn"}})
        break

time.sleep(30)
"""#

    func testACPCloseSessionTerminatesChildProcessEvenWhenIgnoringSIGTERM() async throws {
        let backend = GenericACPBackend(
            id: "acp-close-test",
            command: ["python3", "-u", "-c", Self.stubbornServerScript]
        )

        try await backend.startSession(config: SessionConfig(systemPrompt: "", model: ""))
        let pid = await backend.childPID
        let runningBefore = await backend.isProcessRunning
        XCTAssertNotNil(pid)
        XCTAssertTrue(runningBefore)

        await backend.closeSession()

        let runningAfter = await backend.isProcessRunning
        XCTAssertFalse(runningAfter)
        if let pid {
            XCTAssertNotEqual(kill(pid, 0), 0, "Child process \(pid) should no longer be alive after closeSession")
        }
    }

    func testIsAllowedDesktopToolMatchesExactRegistryNamesOnly() {
        for name in DesktopToolRegistry.toolNames {
            XCTAssertTrue(GenericACPBackend.isAllowedDesktopTool(["toolCall": ["title": .string(name)]]), name)
            XCTAssertTrue(GenericACPBackend.isAllowedDesktopTool(["toolCall": ["name": .string("mcp__freefall__\(name)")]]), name)
            XCTAssertTrue(GenericACPBackend.isAllowedDesktopTool(["toolCall": ["name": .string("mcp__freefall-desktop__\(name)")]]), name)
        }
        // Spoofed titles or unknown desktop_* names must be rejected.
        let rejected: [JSONValue] = [
            ["toolCall": ["title": "bash: echo freefall-desktop"]],
            ["toolCall": ["title": "freefall-desktop"]],
            ["toolCall": ["name": "desktop_evil_exec"]],
            ["toolCall": ["name": "mcp__freefall__bash"]],
            ["toolCall": ["name": "mcp__freefall-desktop__shell"]],
            ["toolCall": ["title": "run_command"]],
        ]
        for params in rejected {
            XCTAssertFalse(GenericACPBackend.isAllowedDesktopTool(params), "Should reject \(params)")
        }
    }

    func testACPTransportErrorScrubsMCPTokenFromStderr() async {
        let secret = "super-secret-mcp-token-999"
        let crashingScript = """
        import sys
        sys.stderr.write("fatal: auth failed for \(secret)\\n")
        sys.stderr.flush()
        sys.exit(1)
        """
        let backend = GenericACPBackend(
            id: "acp-scrub-test",
            command: ["python3", "-u", "-c", crashingScript],
            mcpEndpoint: ACPMCPAttachment(port: 41234, token: secret, bridgePath: "/tmp/bridge")
        )
        do {
            try await backend.startSession(config: SessionConfig(systemPrompt: "", model: ""))
            XCTFail("Expected startSession to fail")
        } catch let err as BackendError {
            XCTAssertFalse(err.description.contains(secret), "Token leaked in error: \(err.description)")
            XCTAssertTrue(err.description.contains("[redacted]"), "Expected [redacted] in error: \(err.description)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
