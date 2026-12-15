# Freefall — Technical Architecture

Freefall is a pure Swift 6 (SwiftUI + AppKit) macOS 15+ menu-bar computer-use agent. One SwiftPM package (`Package.swift`), zero external dependencies, one `.app` bundle. An Xcode project can be regenerated from `project.yml` with `xcodegen generate`. `scripts/build-app.sh` builds via SwiftPM and assembles `build/Freefall.app` (unsigned, ad-hoc friendly).

## Module map

| Module | Path | Responsibility |
|---|---|---|
| `FreefallCore` | `Sources/FreefallCore` | Shared foundation: `Point`/`Size`/`Rect`/`CoordinateConverter`, `SyntheticEventTag`, `JSONValue`, the `ModelBackend` protocol and shared turn types, `DesktopToolRegistry` (the canonical `desktop_*` tool schemas), `PricingCatalog`, `AuditLogger` (text-only), settings |
| `Safety` | `Sources/Safety` | `SafetyPolicyEngine` + `SafetyRules` risk classifier (`safe` / `confirm(medium|high)` / `blocked`), `ConfirmationGate`, `RedactionPolicy`, app-context rules, optional risk probe |
| `Perception` | `Sources/Perception` | `AXTreeExtractor` + `AXPruning` (indexed `e1..eN` nodes with role/label/bbox), `HybridPerceptionPipeline` (AX-first, delta vision only when needed), `PerceptualDiffEngine`, `PrivacyFrameMasker`, `SetOfMarks` fallback for opaque canvases |
| `Control` | `Sources/Control` | `InputExecutor` + `CGEventPoster` (tagged `CGEvent` synthesis), `CursorAnimator` (instant/fast/human), `InterruptMonitor` + `InterruptStateMachine` (human takeover, double-`Esc` kill switch), `GlobalHotkeyManager` (Carbon), `WorkspaceAppFocuser`, `PermissionChecker` |
| `Overlay` | `Sources/Overlay` | Click-through non-activating `NSPanel` overlay: `OverlayStore` (state), `OverlayView` (boxes/arrows/labels/spotlight), `OverlayWindowController`, `OverlayScheduler`, snapshot renderer |
| `MCP` | `Sources/MCP` | Local Desktop MCP server: JSON-RPC 2.0 codec, `DesktopMCPHandler`, `LocalMCPHTTPServer` (loopback HTTP), `MCPHTTPForwarder`, `MCPBridge` (stdio<->HTTP bridge logic), `MCPConfigWriter` (per-session `--mcp-config` files) |
| `Backends` | `Sources/Backends` | `ModelBackend` implementations: `DirectAPI/` (URLSession SSE; Anthropic/OpenAI/Gemini codecs, SSE parser, Keychain store), `CLI/` (persistent headless `stream-json` subprocesses for `claude` and `agy`), `ACP/` (generic JSON-RPC ACP adapter), `Mock/` (fixture backend for tests/benchmarks) |
| `Voice` | `Sources/Voice` | `AudioCapture` (AVAudioEngine), `VoiceActivityDetector`, `SpeechTranscribing` + `WhisperHTTPTranscriberEngine`, `PartialTranscriptStabilizer`, `VoiceSessionController` (barge-in) |
| `Orchestrator` | `Sources/Orchestrator` | Interruptible session actor: turn loop, action chunking (1-6 steps with post-condition assertions), System 2 / System 1 routing |
| `HUD` | `Sources/HUD` | Top-center non-activating `NSPanel` pill (`HUDPanelController`, `HUDPillView`), `HUDState`, settings view, onboarding, `LaunchArguments` parsing, snapshot renderer |
| `FreefallApp` | `Sources/FreefallApp` | `main.swift` + `AppDelegate` (menu bar, hotkey wiring), `CLICommands` (`--self-test`, `--snapshot-hud`, `--demo-overlay`, `--benchmark`) |
| `FreefallMCPBridge` | `Sources/FreefallMCPBridge` | Stdio MCP shim executable forwarding to the app's loopback MCP HTTP endpoint (see below) |

Dependency edges mirror `Package.swift`: `Safety`, `Overlay`, `MCP`, `Voice` depend only on `FreefallCore`; `Perception`/`Control` add `Safety`; `Backends` adds `MCP`; `Orchestrator` composes everything; `HUD` sits on top; the two executables cap the graph.

## Coordinate convention (`CoordinateConverter`)

The app deals with two global coordinate spaces that must never be mixed:

- **CG/AX space** — origin at the top-left of the primary display, y grows **down**. This is what `AXUIElement` bboxes, `CGEvent` posting, and `ScreenCaptureKit` use.
- **AppKit space** — origin at the bottom-left of the primary display, y grows **up**. This is what `NSPanel`/overlay layout uses.

`FreefallCore.CoordinateConverter` holds a single value, `primaryScreenHeight`, and flips around it:

- `cgToAppKit(_:)` / `appKitToCG(_:)` for points: `y' = primaryScreenHeight - y`
- same pair for rects, additionally shifting by the rect height so the rect lands in the same on-screen position: `y' = primaryScreenHeight - y - height`

Because the flip is always around the **primary** display height, secondary displays above or left of the primary get negative CG / above-zero AppKit values naturally; no per-display special cases. All cross-boundary conversions (perception bboxes -> overlay drawing, model `click_xy` -> CGEvent posting) go through this one type; nothing else hand-rolls a flip.

## Synthetic event tag

Every `CGEvent` Freefall synthesizes is stamped with `FreefallCore.SyntheticEventTag.value == 0x4652454546414C4C` (ASCII `"FREEFALL"`) in `eventSourceUserData`. The `InterruptMonitor` event tap filters on this tag:

- events **with** the tag are Freefall's own synthetic events and are ignored by the hijack detector;
- real human `mouseMoved` / `leftMouseDown` (no tag) immediately pause the agent and surface `Paused — you have control` in the HUD.

This is what makes "the human can always grab control" safe without the agent cancelling its own clicks.

## Perception pipeline

1. **AX pass (always, target <15 ms):** frontmost app's `AXUIElement` tree, pruned to visible/interactive/text-bearing nodes, each assigned a short id with role, label, value snippet, and CG-space bbox. `AXSecureTextField` nodes and blocklisted apps (password managers, Keychain) are redacted by `RedactionPolicy` before the tree is ever serialized.
2. **Delta vision pass (conditional):** `ScreenCaptureKit` capture only when the pixel/tile perceptual hash differs from the last visual anchor or the AX tree is too poor (<5 interactive nodes, e.g. Figma/canvas games). Changed regions are cropped, downscaled (default max dimension 1280 px), compressed in memory, optionally annotated with Set-of-Marks boxes.
3. Frames are `PixelBuffer`s in RAM only; they are dropped after the turn and never persisted (see privacy).

## Safety and privacy guarantees

- **Risk tiers:** every step of an `act_batch` is classified before execution — `safe` (auto-run), `confirm(risk: .medium|.high)` (countdown/voice confirm via `ConfirmationGate` for destructive/external actions like send/delete/pay/terminal input), `blocked` (system security panes, password managers, `sudo`/Keychain prompts — never auto-run).
- **Redaction:** `AXSecureTextField` and blocklisted apps are masked before capture or serialization; `PrivacyFrameMasker` paints solid black over blocked windows before any frame leaves the memory of the process.
- **No raw persistence:** raw screenshots and audio buffers live only in RAM for the duration of a turn, then dropped. The audit trail (`AuditLogger`) is text-only: timestamp, session id, action summary, backend/model, latency, token counts, estimated USD cost.
- **Loopback-only control surface:** the MCP endpoint binds to `127.0.0.1` with a per-session bearer token; the token never leaves the machine (see below).

## Loopback MCP HTTP + `FreefallMCPBridge`

CLI/ACP harnesses (`claude -p`, `agy acp`) need access to Freefall's `desktop_*` tools. Those tools are served by one canonical handler, exposed in two ways:

1. **Direct HTTP (preferred for `claude`):** `MCP.LocalMCPHTTPServer` opens a `NWListener` pinned to `requiredInterfaceType = .loopback`, bound to `127.0.0.1` on an **ephemeral port**, serving streamable-HTTP-style JSON-RPC at `POST /mcp` (JSON responses only, body capped at 4 MiB). Every request must carry `Authorization: Bearer <token>`, where the token is generated fresh per session. `MCPConfigWriter` writes the per-session `--mcp-config` file for `claude` (either `{"type":"http", ...}` with the bearer header, or a stdio-bridge command), created with mode `0600`; the token is never logged.
2. **Stdio bridge (for harnesses that only speak stdio MCP):** the app spawns `FreefallMCPBridge --url http://127.0.0.1:<port>/mcp --token <token>`. The bridge speaks newline-delimited JSON-RPC 2.0 on stdin/stdout and forwards each request line to the loopback HTTP endpoint via `MCPHTTPForwarder` (proxy-ignoring ephemeral `URLSession`, 900 s timeout so long tool calls survive). Transport failures are converted to JSON-RPC error responses so the client never hangs; diagnostics never contain the token. `--url` is validated to be plain `http` on `127.0.0.1`/`localhost`/`::1` so the token can never be sent off-machine. `--standalone` runs the same binary as a self-contained stdio MCP server without the app.

Both paths expose the same tool surface defined in `FreefallCore.DesktopToolRegistry`: `desktop_observe`, `desktop_act_batch`, `desktop_annotate`, `desktop_clear_annotations`, `desktop_request_confirmation`, `desktop_done`.

## Backends

All backends implement `FreefallCore.ModelBackend` (`startSession` / `sendTurn` / `cancelTurn` / `closeSession`, with capability flags for images/tool calls/streaming and a cost tier):

- **DirectAPI** — `URLSession` SSE streaming with per-provider codecs (Anthropic, OpenAI, Gemini), exact input/output/cached token accounting and live dollar cost via `PricingCatalog`; API keys in Keychain.
- **CLI** — persistent headless `stream-json` subprocesses (`claude -p`, `agy -p`) kept warm across turns; Freefall's MCP config strips the harness's own coding tools.
- **ACP** — generic Agent Client Protocol adapter (JSON-RPC over stdio) used by `agy acp` and any ACP agent; `session/cancel` maps to instant interruption.
- **Mock/Fixture** — deterministic fixture backend powering offline benchmarks and tests.

The HUD surfaces actual round-trip latency and cost per backend so trade-offs are visible rather than documented away.

## Packaging

- `Resources/Info.plist` — app metadata (`LSUIElement` menu-bar app), permission usage strings, `LSMinimumSystemVersion` 15.0.
- `project.yml` — XcodeGen manifest: per-module static libraries mirroring `Package.swift` dependency edges, the `Freefall` app target, and the `FreefallMCPBridge` tool target. Signing disabled (`CODE_SIGN_IDENTITY: "-"`, no team).
- `scripts/build-app.sh` — SwiftPM build (`CONFIG=debug|release`) plus bundle assembly into `build/Freefall.app` (`Contents/MacOS/Freefall`, `Contents/MacOS/FreefallMCPBridge`, `Contents/Info.plist` validated with `plutil -lint`, `Contents/PkgInfo`).
- `scripts/run-benchmarks.sh` — benchmark runner; see `docs/benchmarks.md`.
