# Freefall agent rules

Read SPEC.md first. Pure Swift 6 macOS app, zero external dependencies, SwiftPM layout already in Package.swift (targets: FreefallCore, Safety, Perception, Control, Overlay, MCP, Backends, Voice, Orchestrator, HUD, FreefallApp, FreefallMCPBridge; tests in Tests/<Name>Tests).

## Build / test (the only working invocation here)
    env CLANG_MODULE_CACHE_PATH=$PWD/.build/modcache swift build --disable-sandbox --cache-path $PWD/.build/spmcache
    env CLANG_MODULE_CACHE_PATH=$PWD/.build/modcache swift test --disable-sandbox --cache-path $PWD/.build/spmcache
Add `--filter <Name>` to narrow tests.

## Rules
- Only edit files in the directories your task names. Other agents work in parallel on other directories. Do not edit Package.swift unless your task says so (if you need a new dependency edge, say so in your final message).
- Replace the `<Target>Module.swift` placeholder in your target only if you want; keeping it is fine.
- Swift 6 strict concurrency: public types Sendable, no data races. Never pass AXUIElement/CGEvent/CGImage across actors.
- Anything touching OS APIs goes behind a protocol so it can be unit-tested with fakes.
- All public API `public`. All UI controls get `.accessibilityIdentifier`.
- No TODO stubs, no placeholder implementations. No git commands. No network access in tests.
- Raw images/audio must never be persisted; audit log is text only.
- When done: run build and your tests, fix until green, and finish with a short report: files created, public API summary, test counts, anything unverified.
