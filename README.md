# Freefall

**A fast, low-cost, bring-your-own-model (BYOM) macOS computer-use & screen-overlay agent.**

Freefall brings OpenAI Skydive–style floating desktop control, real-time voice, and click-through on-screen guidance to macOS—using your own API keys, local models (Ollama / MLX / llama.cpp), or existing CLI subscriptions (`claude`, `agy`, and any ACP agent) at **$0 marginal cost**.

Written in **100% pure Swift 6** (SwiftUI + AppKit + ScreenCaptureKit + SpeechAnalyzer + Vision) with **zero external dependencies**.

---

## Key Features

- **Accessibility-First + Delta Vision:** Reads the frontmost app's `AXUIElement` tree in `<15 ms`, capturing scaled `ScreenCaptureKit` delta frames (and Vision OCR Set-of-Marks grids for opaque canvas apps like Blender, Figma, or Excalidraw) only when needed.
- **Speculative Early Execution & Action Chunking:** Pre-focuses safe reversible app intents while you are still speaking, executes pure single-app commands locally in `~20 ms` (0 LLM turns), and batches 1–6 deterministic steps per turn with post-condition checks.
- **Bring Your Own Model (BYOM):**
  - **Direct APIs:** Anthropic Messages, OpenAI, Google Gemini, OpenRouter, Groq, Fireworks, and any OpenAI-compatible endpoint (API keys stored in macOS Keychain).
  - **Local Models ($0):** Ollama, LM Studio, `mlx_vlm.server`, `llama-server`, vLLM.
  - **CLI & ACP Subscriptions ($0 extra):** Persistent warm `claude` (`stream-json`), `agy acp` (Antigravity ACP), `claude-agent-acp`, and any custom Agent Client Protocol (ACP) agent connected over a local loopback MCP server.
  - **Hybrid System 2 / System 1 Split:** Optional frontier planner + fast/local executor with automatic escalation.
- **Native macOS Floating HUD & Click-Through Overlay:**
  - Global hotkey (`Ctrl+Space`, configurable), draggable native-vibrancy Spotlight-style HUD pill, Skydive-style adaptive floating speech bubbles (`desktop_say`), and an on-demand Transcript drawer.
  - Multi-screen click-through transparent `NSPanel` overlay drawing boxes, arrows, labels, spotlights, cursor halos, and step captions without stealing focus.
- **Act & Guide Modes:** Toggle between autonomous desktop control (`Act`) and hands-off visual coaching (`Guide`, hard-blocking all cursor/keyboard input while annotating the screen).
- **Real-Time Voice & Instant Interruption:**
  - On-device VAD + self-healing streaming Apple `SpeechAnalyzer` / `SFSpeechRecognizer` (plus optional local Whisper HTTP adapter) with voice barge-in and seamless voice + text switching.
  - Move your physical mouse to pause immediately (`CGEventTap` filtering synthetic events); double-press `Esc` (`<1 s`) for a hard kill switch.
- **Privacy & Safety Guardrails:**
  - Risk-tiered policy engine (`.safe` / `.confirm` with 3-second countdown or voice `"yes"`/`"cancel"` / `.blocked` for password managers, System Settings Security/Privacy panes, `AXSecureTextField`, and `sudo`/Keychain prompts).
  - Raw screenshots and audio live strictly in RAM and are zeroed (`memset_s`) immediately after each turn; sensitive app windows are masked to solid black before capture; optional local SQLite + JSONL audit log records text summaries only.

---

## Requirements

- **macOS 15.0+** (Apple Silicon recommended; macOS 26+ unlocks native `SpeechAnalyzer`)
- **Xcode 16+ / Swift 6.0+**
- macOS permissions (guided in-app):
  - **Accessibility** (for `AXUIElement` reading, `CGEvent` control, and mouse-move interruption)
  - **Screen Recording** (for `ScreenCaptureKit` delta vision & canvas fallback)
  - **Microphone & Speech Recognition** (optional, for voice mode)

---

## Quick Start

### Build & Run `Freefall.app`

```bash
./scripts/build-app.sh
open build/Freefall.app
```

`build-app.sh` builds an optimized release (`-O`) bundle at `build/Freefall.app` (including the bundled `FreefallMCPBridge`) and auto-signs with your local `Apple Development` certificate if available so macOS preserves Accessibility and Screen Recording grants across rebuilds.

### Build & Test with SwiftPM

```bash
swift build
swift test
```

Run the offline benchmark comparison across all 5 backend profiles:

```bash
./scripts/run-benchmarks.sh
```

Generate an Xcode project (optional, requires `xcodegen`):

```bash
xcodegen generate
open Freefall.xcodeproj
```

### CLI & Diagnostic Modes

```bash
Freefall --self-test                                    # Verify settings, panels, hotkey, permissions
Freefall --fixture Tests/Fixtures/safari_hn_scenario.json # Offline end-to-end fixture run
Freefall --benchmark [--live]                           # Compare latency, tokens & cost across backends
Freefall --snapshot-hud /tmp/freefall-snaps             # Render all HUD states to PNGs offscreen
Freefall --demo-overlay --screenshot-out /tmp/ov.png    # Render demo overlay offscreen
Freefall --mcp-stdio                                    # Run standalone stdio MCP server
```

---

## Architecture

```
Sources/
├── FreefallCore/        # Protocols, 7-tool schema, CoordinateConverter, Settings, Pricing, AuditLogger
├── Safety/              # Risk classifier, RedactionPolicy, ConfirmationGate, RiskProbeProvider
├── Perception/          # AXTreeExtractor, PerceptualDiffEngine, PrivacyFrameMasker, ScreenCaptureKit, Vision SoM
├── Control/             # CGEventPoster, CursorAnimator, InputExecutor, InterruptMonitor, Carbon Hotkey
├── Overlay/             # Multi-screen click-through NSPanel annotation canvas
├── MCP/                 # JSON-RPC 2.0, loopback HTTP MCP server (Bearer + Origin/Host guards), Stdio bridge
├── Backends/            # DirectAPI (Anthropic/OpenAI/Gemini/Ollama/MLX), GenericACP, Claude/Agy stream-json
├── Voice/               # Local VAD, AVAudioEngine capture, self-healing SpeechAnalyzer/SFSpeech + Whisper
├── Orchestrator/        # Interruptible session actor, SpeculativeIntentRouter, HybridSplitRouter, Benchmarks
├── HUD/                 # Native-vibrancy HUD pill, adaptive speech bubbles, Transcript, Settings, Onboarding
├── FreefallApp/         # Menu bar app, AppDelegate, CLI launch modes
└── FreefallMCPBridge/   # Thin stdio <-> loopback HTTP MCP forwarder
```

See [docs/architecture.md](docs/architecture.md), [docs/benchmarks.md](docs/benchmarks.md), and [SPEC.md](SPEC.md) for full technical details.

---

## Security & Privacy

- API keys are stored in the **macOS Keychain** (`kSecAttrAccessibleWhenUnlocked`) or read from environment variables—never written to `config.json`, logs, or URL query strings.
- The local MCP server binds strictly to `127.0.0.1` on an ephemeral port with a 256-bit random per-session Bearer token, constant-time comparison, and `Origin`/`Host` DNS-rebinding checks.
- Raw image and audio buffers are never persisted to disk and are wiped in RAM after use.
- Blocklisted password managers (`1Password`, `Bitwarden`, `Keychain Access`, `Apple Passwords`) and `AXSecureTextField` elements are redacted and masked to solid black before capture.
