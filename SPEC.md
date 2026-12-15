# Freefall — Specification

> A fast, low-cost, bring-your-own-model (BYOM) macOS computer-use & screen-overlay agent with feature parity to OpenAI Skydive—supporting direct APIs, local models, and existing CLI subscriptions (`claude`, `agy`, and any ACP agent).

---

## 1. Goals & Core Thesis

OpenAI Skydive is fast because it kills the turn-based screenshot loop and streams continuous desktop video + audio into a frontier model—at massive token burn and a $100–$500/mo Pro paywall (plus EEA geo-blocks).

**Freefall's thesis:** you can get ~90% of Skydive's perceived speed and full feature parity at **5–10% of the cost** (or $0 marginal cost on existing CLI subscriptions / local models) by combining:
1. **Accessibility-first perception** (`AXUIElement` tree) with **event-driven delta vision** (`ScreenCaptureKit` only when pixels change or the UI tree is opaque).
2. **Action chunking** (emitting 1–6 deterministic steps per model turn and executing them locally at native speed with post-condition checks).
3. **Optional System 2 / System 1 split** (smart model plans; fast/cheap or local model grounds and clicks).
4. **Warm persistent sessions** across all backends—including direct APIs, local servers, headless streaming CLIs, and ACP servers.
5. **Live cost & speed HUD** (shows tokens, latency, and estimated `$` cost per task in real time).

---

## 2. Feature Parity Matrix (vs. OpenAI Skydive)

| Capability | Skydive | Freefall |
|---|---|---|
| **Global Activation** | `Ctrl+Space`, Dock, sidebar | Global hotkey (`Ctrl+Space` default, configurable), menu bar icon, Dock |
| **Floating HUD** | Top-center compact pill | Top-center floating `NSPanel` pill (voice waveform, text input, active model, live cost/latency badge, stop button) |
| **Voice + Text Interop** | Seamless switch mid-session, acts while speaking | Local VAD + streaming STT (WhisperKit / `whisper.cpp` / Apple Speech) + text input in the same session; speculative early-start on stable partial transcripts |
| **Desktop Control** | Click, type, scroll, hotkeys, app switching | `CGEvent` + `AXUIElement` actions + AppleScript/app focus; configurable cursor animation speed (`Instant`, `Fast`, `Human`) |
| **On-Screen Overlay** | Highlights, arrows, labels, teaching/guide visuals | Full-screen click-through transparent `NSPanel` (`ignoresMouseEvents = true`) drawing boxes, arrows, callouts, cursor halo, and step captions |
| **Guide / Coach Mode** | Annotates screen without taking over cursor | First-class toggle (`Act` vs `Guide`): highlights where to click and explains without touching mouse/keyboard |
| **Live Interruption** | Move mouse, speak, or double-`Esc` | Physical mouse-movement listener (`CGEventTap` filtering synthetic events) pauses immediately; voice barge-in cancels active turn; double-`Esc` (<1s) aborts session |
| **Speed Profiles** | Default / Fastest | `Careful` (single-step + verify), `Default` (chunked + AX-first), `Fastest` (aggressive chunking + fast/local System 1) |
| **Safety Guardrails** | Real-time checks + pause before destructive actions | Deterministic risk classifier + optional fast LLM/probe check; mandatory countdown/confirm HUD before deletes, sends, payments, terminal writes |
| **Privacy** | No raw video/audio stored | 100% local capture & STT; raw frames discarded in memory immediately after turn; `AXSecureTextField` / password windows masked before capture |
| **Model & Billing Lock-in** | OpenAI Pro ($100–$500/mo), blocked in EEA/UK/CH | **Any model, anywhere:** Direct APIs, OpenRouter, Ollama/MLX, `agy` (Antigravity), `claude` (Claude Code), or any ACP agent |

---

## 3. High-Level Architecture

Single native macOS app written in **Pure Swift** (Swift 6 / SwiftUI / AppKit, SwiftPM + Xcode target)—one `.app` bundle, zero sidecars, zero IPC overhead:

```
┌─────────────────────────────────────────────────────────────────┐
│  Freefall.app (Pure Swift / SwiftUI / AppKit)                   │
│  ├── UI Layer                                                   │
│  │   ├── Floating HUD Pill (top-center NSPanel, non-activating) │
│  │   └── Full-Screen Overlay Canvas (click-through NSPanel)     │
│  ├── Native OS Layer                                            │
│  │   ├── Perception: AXUIElement Extractor + ScreenCaptureKit   │
│  │   ├── Input Executor: CGEvent + AX Action + Smooth Cursor    │
│  │   ├── Human Hijack & Kill Switch: CGEventTap (mouse + 2x Esc)│
│  │   └── Voice I/O: AVAudioEngine + VAD + WhisperKit / Speech   │
│  └── Agent Engine (Swift Concurrency / Actors)                  │
│      ├── Session & Turn Orchestrator (interruptible state mach.)│
│      ├── Perception Diff & Set-of-Marks (SoM) Composer          │
│      ├── Safety Policy Engine (risk tiers + confirmation gate)  │
│      ├── Local Desktop MCP Server (Swift MCP / stdio+HTTP)      │
│      └── Model & Harness Adapter Layer                          │
│          ├── Direct APIs (URLSession SSE: Anthropic/OpenAI/etc.)│
│          ├── Local Servers (Ollama, MLX-VLM, LM Studio, llama)  │
│          ├── Antigravity (`agy acp` / `agy -p stream-json`)     │
│          ├── Claude Code (`claude -p stream-json` / claude-acp) │
│          └── Generic ACP Adapter (Foundation.Process + JSON-RPC)│
└─────────────────────────────────────────────────────────────────┘
```

### Why Pure Swift?
- **Zero-flicker native OS primitives:** Click-through multi-Space `NSPanel` overlays, `ScreenCaptureKit`, `AXUIElement`, `CGEventTap`, and Apple Silicon `WhisperKit` / `SpeechAnalyzer` are all first-class Swift APIs.
- **Single-binary distribution:** Ships as one signed `.app` / DMG / Homebrew cask with instant startup and no bundled Node/Bun/Python runtime.
- **Simple protocol plumbing:** Provider streaming is `URLSession` SSE, ACP/MCP are plain JSON-RPC 2.0 `Codable` structs over stdio/HTTP (using `modelcontextprotocol/swift-sdk` or lightweight custom transport), and CLI harnesses run via `Foundation.Process`.

---

## 4. Perception & Speed Architecture (How It Stays Fast & Cheap)

### 4.1 Hybrid Perception Pipeline
Every observation turn constructs the cheapest representation that still gives accurate grounding:

1. **AX Tree Pass (always runs, <15ms):**
   - Queries the frontmost app's `AXUIElement` hierarchy (pruned to visible, interactive, or text-bearing nodes within the active window).
   - Assigns short integer IDs (`e1`, `e2`, ...) with role, label/title, value snippet, and screen bounding box `(x, y, w, h)`.
   - Redacts any node with role `AXSecureTextField` or apps on the user's privacy blocklist (e.g., 1Password, Keychain).
2. **Delta Vision Pass (conditional):**
   - Uses `ScreenCaptureKit` to grab the active display or active window into memory.
   - Computes a fast perceptual hash / tile diff against the previous frame.
   - **Skips sending an image** if the AX tree is rich and unchanged since the last visual anchor, OR sends **only the cropped changed region / active window** compressed to WebP/JPEG (configurable max dimension, default `1280px`).
   - **Canvas / Opaque App Fallback:** If the frontmost window has <5 interactive AX nodes (e.g., Figma, games, PDFs, remote desktop, custom Electron canvas), automatically attaches a full window frame with optional **Set-of-Marks (SoM)** coordinate grid or OCR bounding boxes.

### 4.2 Action Chunking & Speculative Execution
- Instead of 1 click per LLM round-trip, the model may return an `act_batch` of up to 6 steps (e.g., `focus_app("Safari") -> hotkey("cmd+l") -> type("github.com") -> key("enter")`).
- Each step can declare an optional lightweight local assertion (e.g., `expect_focused_app`, `expect_ax_element`, `wait_for_change_ms`).
- If an assertion fails or the user moves the mouse, the batch aborts immediately and reports exact progress (`completed: 2/4`) back to the model.

### 4.3 Optional System 2 / System 1 Routing
Users can run either:
- **Single-Model Mode:** One backend handles both planning and UI actions.
- **Hybrid Split Mode:**
  - **Planner (System 2):** High-reasoning model (e.g., Claude via `claude`, Gemini 4 Neon via `agy`, or API) decides the high-level plan and recovers from errors.
  - **Executor (System 1):** Ultra-fast/cheap model (e.g., Gemini Flash / Haiku / Groq / local MLX-VLM / Jev-style decision router) executes routine UI clicks from the AX tree at sub-300ms latency.

---

## 5. Universal Model & Harness Adapters (BYOM)

All backends implement a single Swift protocol:

```swift
protocol ModelBackend: Sendable {
    var id: String { get }
    var capabilities: BackendCapabilities { get }

    func startSession(config: SessionConfig) async throws
    func sendTurn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult
    func cancelTurn() async
    func closeSession() async
}
```

### 5.1 Direct API Backends (Lowest Latency)
- **Providers:** Anthropic Messages API, OpenAI Responses/Chat Completions, Google Gemini API, OpenRouter, Groq, Fireworks, and any OpenAI-compatible endpoint.
- Uses native streaming tool calls + image blocks.
- Tracks exact input/output/cached tokens and computes live dollar cost.

### 5.2 Local Model Backends ($0 Marginal Cost)
- **Providers:** Ollama, LM Studio, `mlx_vlm.server`, `llama-server` (`llama.cpp`), vLLM.
- Works offline; ideal as the System 1 executor or for privacy-sensitive workflows.

### 5.3 Antigravity CLI Backend (`agy`) — Subscription / Workspace
Two verified integration paths (tested against local `agy` CLI):

1. **Primary — Native ACP (`agy acp`):**
   - Spawns a persistent `agy acp --stdio --dangerously-skip-permissions` (or scoped permissions) child process.
   - Connects via JSON-RPC 2.0 ACP handshake (`initialize` -> `session/new` -> `session/prompt`).
   - Checks `agentCapabilities.promptCapabilities.image`:
     - If `true`, sends delta screenshots inline as ACP `image` content blocks (`{ type: "image", mimeType: "image/jpeg", data: "<base64>" }`).
     - If `false`, passes a local ephemeral frame path and lets the model inspect via Freefall's MCP tool.
   - Exposes Freefall's **Desktop Control MCP Server** to the session so the model calls `desktop_act_batch`, `desktop_annotate`, `desktop_observe` natively.
   - Uses ACP `session/cancel` for instant interruption on mouse-move or voice barge-in.
2. **Fallback — Persistent Headless NDJSON:**
   - `agy -p --input-format stream-json --output-format stream-json --model <model> --effort <effort> --disable-slash-commands`
   - Keeps one process warm; writes one NDJSON user turn per line to stdin and reads streaming events from stdout.

### 5.4 Claude Code Backend (`claude`) — Subscription
Two verified integration paths (tested against local `claude` CLI):

1. **Primary — Persistent Headless NDJSON (`stream-json`):**
   - Spawns:
     ```bash
     claude -p \
       --input-format stream-json \
       --output-format stream-json \
       --include-partial-messages \
       --tools "" \
       --strict-mcp-config \
       --mcp-config /tmp/freefall-mcp-<session>.json \
       --system-prompt-file <freefall-system-prompt.md> \
       --model <sonnet|opus|...> \
       --effort <low|medium|high>
     ```
   - `--tools ""` + `--strict-mcp-config` strips coding tools so Claude only sees Freefall's Desktop Control MCP tools (smaller prompt, faster turns, safer sandbox).
   - Persistent `stream-json` avoids cold-starting Node/CLI on every turn.
   - Supports multimodal image blocks in `stream-json` user messages (or temp image path via MCP).
2. **Alternative — ACP Bridge:**
   - Spawns `@agentclientprotocol/claude-agent-acp` through the exact same Generic ACP Adapter used by `agy acp`.

### 5.5 Generic ACP & Other CLI Backends
- Any agent implementing the Agent Client Protocol (`agy acp`, `claude-agent-acp`, OpenCode ACP, Codex ACP bridges, custom agents) works automatically via a single config entry:
  ```json
  {
    "name": "my-acp-agent",
    "type": "acp",
    "command": ["agy", "acp"],
    "model": "gemini-4-hydrogen"
  }
  ```
- **Honest Trade-off Documented in UI:** CLI/ACP harnesses reuse existing subscriptions ($0 extra API cost) and stay warm via persistent stdio, but carry harness prompt overhead and slightly higher per-turn latency than direct APIs. Freefall's HUD surfaces actual round-trip latency so users can compare backends directly.

---

## 6. Desktop Control Tool / MCP Schema

Both direct APIs (via native function calling) and CLI/ACP harnesses (via Freefall's local MCP server) share the same minimal tool surface:

- `desktop_observe({ mode: "ax" | "ax+vision" | "window_vision", crop?: Rect })`
  Returns active app, window title, indexed AX tree, and optional screenshot.
- `desktop_act_batch({ steps: ActionStep[], cursor_speed?: "instant" | "fast" | "human" })`
  Executes 1–6 actions:
  - `click_element(id, button?, clicks?)` (resolves live AX center at execution time—survives minor layout shifts)
  - `click_xy(x, y, button?, clicks?)` (for canvas/vision fallback)
  - `drag(from, to)`
  - `type_text(text, submit?)`
  - `hotkey(keys[])`
  - `scroll(dx, dy, at?)`
  - `focus_app(bundle_id_or_name)`
  - `wait(ms)`
- `desktop_annotate({ items: OverlayItem[], duration_ms?: number })`
  Draws boxes, arrows, labels, or spotlight dims on the click-through overlay (used in both `Act` and `Guide` modes).
- `desktop_clear_annotations()`
- `desktop_request_confirmation({ summary: string, risk: "medium" | "high", details: string })`
  Pauses execution and displays a confirm/cancel prompt in the HUD.
- `desktop_done({ summary: string })`

---

## 7. Voice, Barge-In & Interruption

- **Mic Pipeline:** Continuous audio capture only while a session is active (strict mic-active indicator in HUD).
- **VAD + Local STT:** Silero VAD detects speech start/end locally; WhisperKit (Apple Silicon Neural Engine) or `whisper.cpp` / Apple Speech transcribes with <250ms tail latency.
- **Voice Barge-In:** Speech onset while the agent is acting immediately sends `cancelTurn()` (or ACP `session/cancel`), halts any in-flight `act_batch`, and queues the new instruction.
- **Physical Takeover:** A passive `CGEventTap` listens for `mouseMoved` / `leftMouseDown` where `eventSourceUserData != FREEFALL_SYNTHETIC_TAG`. Any real human mouse movement immediately pauses the agent and shows `Paused — you have control` in the HUD.
- **Hard Kill Switch:** Pressing `Esc` twice within 1000ms terminates the active session, clears overlays, and stops mic capture.

---

## 8. Safety, Permissions & Privacy

### Required macOS Permissions (Guided Onboarding)
1. **Accessibility** (required for `AXUIElement` reading, `CGEvent` control, and human-mouse detection).
2. **Screen Recording** (required for `ScreenCaptureKit` delta vision; text+AX-only fallback works even before granting).
3. **Microphone** (optional; only requested when enabling voice mode).

### Risk-Tiered Action Gate
Before any `act_batch` executes, the local Safety Policy Engine inspects every step against:
- **Safe (auto-run):** Focus app, scroll, click navigation/tabs, read-only shortcuts, annotations.
- **Confirm (3-second countdown or explicit click/voice "yes"):** Clicking buttons matching destructive/external keywords (`Send`, `Delete`, `Remove`, `Purchase`, `Pay`, `Submit`, `Publish`, `Empty Trash`), `Cmd+Backspace` in Finder, typing into Terminal/shell apps, or interacting with financial/email send dialogs.
- **Blocked (never auto-run):** System Settings security/privacy panes, password managers, `AXSecureTextField` extraction, `sudo`/Keychain prompts.

### Privacy Defaults
- Raw screenshots and audio buffers live strictly in RAM and are zeroed/dropped right after a turn.
- Sensitive apps (configurable blocklist, pre-populated with 1Password, Bitwarden, Keychain Access, Apple Passwords) are masked to solid black rectangles before any frame leaves the machine.
- Local SQLite/JSONL audit log stores only text action summaries and cost metrics (toggleable).

---

## 9. Suggested Directory Layout

```
freefall/
├── SPEC.md
├── Package.swift                # SwiftPM manifest (app + testable engine modules)
├── Sources/
│   ├── FreefallApp/             # Entry point, menu bar, global hotkey, onboarding
│   ├── HUD/                     # Top-center floating pill, settings, cost/latency badge
│   ├── Overlay/                 # Click-through transparent annotation canvas
│   ├── Perception/              # AXUIElement extractor + ScreenCaptureKit delta + SoM
│   ├── Control/                 # CGEvent executor, smooth cursor, hijack/Esc CGEventTap
│   ├── Voice/                   # AVAudioEngine + VAD + WhisperKit / Apple Speech
│   ├── Orchestrator/            # Interruptible session actor, action chunking, System 1/2
│   ├── Safety/                  # Risk classifier, confirmation gate, app/field redaction
│   ├── MCP/                     # Local Freefall Desktop MCP server (for CLI/ACP harnesses)
│   └── Backends/
│       ├── DirectAPI/           # URLSession SSE (Anthropic, OpenAI, Gemini, OpenRouter, Ollama/MLX)
│       ├── ACP/                 # Generic ACP JSON-RPC stdio client (`agy acp`, `claude-agent-acp`)
│       └── CLI/                 # Persistent `stream-json` subprocesses (`claude`, `agy`)
├── Tests/                       # Unit tests (AX pruning, risk rules, JSON-RPC/ACP framing, batching)
└── docs/                        # Benchmarks, architecture notes, demo scripts
```

---

## 10. Phased Build Milestones

### M0 — Native Skeleton & Permissions (Day 1)
- Swift macOS menu bar app + `Ctrl+Space` global hotkey + top-center floating HUD pill (text input).
- Click-through full-screen overlay `NSPanel` that can render a test highlight box + label.
- Permission status checks (Accessibility, Screen Recording, Mic) + double-`Esc` kill switch + human mouse-move detector.
- **Done when:** Pressing `Ctrl+Space` toggles the pill, a test command draws an annotation over another app without stealing focus, and moving the mouse cancels it.

### M1 — AX-First Perception + Action Executor + Direct API (Day 2–3)
- `AXUIElement` tree extractor + `ScreenCaptureKit` delta capture + `CGEvent` `act_batch` executor.
- In-process Swift orchestrator actor with one direct API backend (`URLSession` SSE for OpenRouter / Anthropic / Gemini) + live latency & `$` cost counter in HUD.
- **Done when:** Typing *"open Safari, search for Hacker News, and open the top post"* executes end-to-end with visible cursor/highlights, interrupts cleanly on mouse move, and reports cost.

### M2 — CLI & ACP Backends (`agy` + `claude`) (Day 4–5)
- Local Freefall Desktop MCP server.
- Generic ACP adapter verified with `agy acp`.
- Persistent `stream-json` adapter verified with `claude -p --input-format stream-json --output-format stream-json --tools "" --strict-mcp-config ...`.
- Model switcher dropdown in the HUD pill (switch between Direct API, Local Ollama/MLX, `agy`, and `claude`).
- **Done when:** The same multi-app task runs on Direct API, `agy acp`, and `claude` from the model picker without changing app code.

### M3 — Guide Mode, Safety Gate & Canvas Fallback (Day 6–7)
- `Guide` mode (annotates screen with arrows/steps without moving cursor).
- Risk classifier + HUD confirmation gate for destructive/external actions.
- Set-of-Marks / vision fallback for opaque canvas apps (Figma, Electron, etc.).
- **Done when:** Asking *"show me how to export a PDF in Preview"* guides with overlays only; asking to delete a file triggers the confirmation pause.

### M4 — Real-Time Voice & Barge-In (Day 8–10)
- Local VAD + WhisperKit / `whisper.cpp` streaming transcription.
- Seamless voice + text switching in the same session + voice barge-in cancelling in-flight turns.
- **Done when:** Speaking a request, interrupting mid-action with *"no, click the other tab"*, and finishing by typing works smoothly.

### M5 — Hybrid System 2 / System 1 Router & Benchmarks (Polish / X Launch)
- Optional split-model mode (frontier planner + local MLX / fast API executor).
- Benchmark script comparing task time and `$` cost across backends (Direct API vs Local MLX vs `agy` vs `claude`) for transparent demo charts.
