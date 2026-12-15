import Foundation
import FreefallCore
import Safety
import Perception
import Control
import Overlay
import MCP
import Backends

/// One row in a `BenchmarkReport`, representing a single backend profile run.
public struct BenchmarkRow: Codable, Sendable, Equatable {
    public var backendName: String
    public var costTier: String
    public var mode: String
    public var turns: Int
    public var wallClockMs: Int
    public var tokensIn: Int
    public var tokensOut: Int
    public var estimatedCostUSD: Double
    public var status: String
    public var notes: String

    public init(
        backendName: String,
        costTier: String,
        mode: String,
        turns: Int,
        wallClockMs: Int,
        tokensIn: Int,
        tokensOut: Int,
        estimatedCostUSD: Double,
        status: String,
        notes: String
    ) {
        self.backendName = backendName
        self.costTier = costTier
        self.mode = mode
        self.turns = turns
        self.wallClockMs = wallClockMs
        self.tokensIn = tokensIn
        self.tokensOut = tokensOut
        self.estimatedCostUSD = estimatedCostUSD
        self.status = status
        self.notes = notes
    }
}

/// Complete benchmark result across all compared backend profiles.
public struct BenchmarkReport: Codable, Sendable, Equatable {
    public var mode: String
    public var task: String
    public var generatedAt: String
    public var rows: [BenchmarkRow]

    public init(mode: String, task: String, generatedAt: String, rows: [BenchmarkRow]) {
        self.mode = mode
        self.task = task
        self.generatedAt = generatedAt
        self.rows = rows
    }

    /// Renders a Markdown summary table followed by a fenced ```json block for machine extraction.
    public func renderMarkdown() -> String {
        var lines: [String] = []
        lines.append("| Backend | Cost Tier | Mode | Turns | Wall Clock (ms) | Tokens In | Tokens Out | Est. Cost (USD) | Status | Notes |")
        lines.append("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | --- | --- |")
        for row in rows {
            let costStr = String(format: "$%.5f", row.estimatedCostUSD)
            let safeNotes = row.notes.replacingOccurrences(of: "|", with: "\\|")
            lines.append("| \(row.backendName) | \(row.costTier) | \(row.mode) | \(row.turns) | \(row.wallClockMs) | \(row.tokensIn) | \(row.tokensOut) | \(costStr) | \(row.status) | \(safeNotes) |")
        }

        lines.append("")
        lines.append("```json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self), let json = String(data: data, encoding: .utf8) {
            lines.append(json)
        } else {
            lines.append("{}")
        }
        lines.append("```")
        return lines.joined(separator: "\n")
    }
}

/// Reproducible benchmark suite comparing Freefall's 5 backend profiles on a standard multi-step UI task.
public struct BenchmarkRunner: Sendable {
    public static let standardTask = "Open Safari, search for Hacker News, and open the top post"

    public init() {}

    /// Runs the 5-profile benchmark in offline fixture mode (`live: false`) or live mode (`live: true`).
    public static func run(
        live: Bool = false,
        settings: FreefallSettings = .defaults,
        pricing: PricingCatalog = .standard
    ) async -> BenchmarkReport {
        let mode = live ? "live" : "offline"
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let rows: [BenchmarkRow]
        if live {
            rows = await runLiveProfiles(settings: settings, pricing: pricing)
        } else {
            rows = await runOfflineProfiles(pricing: pricing)
        }
        return BenchmarkReport(mode: mode, task: standardTask, generatedAt: timestamp, rows: rows)
    }

    // MARK: - Offline Fixture Profiles

    private struct OfflineProfile: Sendable {
        let backendName: String
        let model: String
        let costTier: CostTier
        let perTurnMs: Int
        let inputTokensPerTurn: [Int]
        let outputTokensPerTurn: [Int]
        let cachedTokensPerTurn: [Int]
        let notes: String
    }

    private static func runOfflineProfiles(pricing: PricingCatalog) async -> [BenchmarkRow] {
        let singleProfiles: [OfflineProfile] = [
            OfflineProfile(
                backendName: "Direct API (claude-sonnet-4-5)",
                model: "claude-sonnet-4-5",
                costTier: .api,
                perTurnMs: 420,
                inputTokensPerTurn: [420, 510, 380],
                outputTokensPerTurn: [85, 95, 45],
                cachedTokensPerTurn: [100, 320, 300],
                notes: "Direct Anthropic SSE streaming"
            ),
            OfflineProfile(
                backendName: "Local MLX/Ollama (qwen2.5vl:7b)",
                model: "qwen2.5vl:7b",
                costTier: .local,
                perTurnMs: 260,
                inputTokensPerTurn: [420, 510, 380],
                outputTokensPerTurn: [85, 95, 45],
                cachedTokensPerTurn: [0, 0, 0],
                notes: "On-device local model ($0 marginal)"
            ),
            OfflineProfile(
                backendName: "Antigravity ACP (agy acp)",
                model: "gemini-4-hydrogen",
                costTier: .subscription,
                perTurnMs: 680,
                inputTokensPerTurn: [860, 920, 740],
                outputTokensPerTurn: [90, 100, 50],
                cachedTokensPerTurn: [400, 620, 580],
                notes: "Persistent ACP subprocess ($0 extra; harness overhead)"
            ),
            OfflineProfile(
                backendName: "Claude Code CLI (claude)",
                model: "sonnet",
                costTier: .subscription,
                perTurnMs: 740,
                inputTokensPerTurn: [910, 980, 790],
                outputTokensPerTurn: [95, 105, 50],
                cachedTokensPerTurn: [450, 680, 620],
                notes: "Persistent stream-json CLI ($0 extra; harness overhead)"
            ),
        ]

        var rows: [BenchmarkRow] = []
        for profile in singleProfiles {
            let row = await runSingleOfflineProfile(profile, pricing: pricing)
            rows.append(row)
        }
        rows.append(await runHybridOfflineProfile(pricing: pricing))
        return rows
    }

    private static func runSingleOfflineProfile(_ profile: OfflineProfile, pricing: PricingCatalog) async -> BenchmarkRow {
        let scenario = makeStandardScenario(
            id: profile.backendName,
            inputTokens: profile.inputTokensPerTurn,
            outputTokens: profile.outputTokensPerTurn,
            cachedTokens: profile.cachedTokensPerTurn
        )
        let clock = SimulatedStepClock(stepMs: profile.perTurnMs)
        let backend = FixtureModelBackend(scenario: scenario, id: profile.backendName, nowMs: { clock.tick() })
        let dispatcher = await makeOfflineDispatcher()
        let orchestrator = SessionOrchestrator(dispatcher: dispatcher, pricing: pricing)

        do {
            try await orchestrator.startSession(
                backend: backend,
                mode: .act,
                speedProfile: .default,
                model: profile.model,
                costTierOverride: profile.costTier
            )
            let snapshot = await orchestrator.submitUserInstruction(standardTask)
            let turns = await backend.turnsReplayed
            await orchestrator.closeSession()

            return BenchmarkRow(
                backendName: profile.backendName,
                costTier: profile.costTier.rawValue,
                mode: "offline",
                turns: turns,
                wallClockMs: max(1, snapshot.latencyMs),
                tokensIn: snapshot.tokensIn,
                tokensOut: snapshot.tokensOut,
                estimatedCostUSD: snapshot.costUSD,
                status: snapshot.phase == .completed ? "ok" : snapshot.phase.rawValue,
                notes: profile.notes
            )
        } catch {
            return BenchmarkRow(
                backendName: profile.backendName,
                costTier: profile.costTier.rawValue,
                mode: "offline",
                turns: 0,
                wallClockMs: 0,
                tokensIn: 0,
                tokensOut: 0,
                estimatedCostUSD: 0,
                status: "error",
                notes: "error: \(error.localizedDescription)"
            )
        }
    }

    private static func runHybridOfflineProfile(pricing: PricingCatalog) async -> BenchmarkRow {
        // System 2 planner (claude-sonnet-4-5, API) handles Turn 1 planning & initial batch,
        // then System 1 executor (qwen2.5vl:7b, local $0) handles Turns 2-3 routine AX actions.
        let plannerScenario = FixtureScenario(
            id: "hybrid-s2-planner",
            turns: [
                FixtureTurn(
                    expectContains: "Hacker News",
                    events: [
                        .text("Planning Safari Hacker News search via System 2."),
                        .toolCall(
                            name: DesktopToolName.actBatch,
                            arguments: .object([
                                "steps": .array([
                                    .object(["action": .string("focus_app"), "bundle_id_or_name": .string("Safari")]),
                                    .object(["action": .string("hotkey"), "keys": .array([.string("cmd"), .string("l")])]),
                                    .object(["action": .string("type_text"), "text": .string("hacker news"), "submit": .bool(true)]),
                                ]),
                                "cursor_speed": .string("fast"),
                            ]),
                            id: "hyb_s2_1"
                        ),
                        .usage(TokenUsage(input: 420, output: 85, cachedInput: 100)),
                    ],
                    stopReason: .toolUse
                ),
            ]
        )

        let executorScenario = FixtureScenario(
            id: "hybrid-s1-executor",
            turns: [
                FixtureTurn(
                    events: [
                        .text("Executing AX click via System 1."),
                        .toolCall(
                            name: DesktopToolName.annotate,
                            arguments: .object([
                                "items": .array([
                                    .object([
                                        "id": .string("top-post-box"),
                                        "kind": .string("box"),
                                        "rect": .object(["x": .number(120), "y": .number(160), "width": .number(520), "height": .number(28)]),
                                        "text": .string("Top Hacker News post"),
                                    ]),
                                ]),
                                "duration_ms": .number(5000),
                            ]),
                            id: "hyb_s1_1"
                        ),
                        .toolCall(
                            name: DesktopToolName.actBatch,
                            arguments: .object([
                                "steps": .array([
                                    .object(["action": .string("click_element"), "id": .string("e1"), "button": .string("left"), "clicks": .number(1)]),
                                ]),
                                "cursor_speed": .string("fast"),
                            ]),
                            id: "hyb_s1_2"
                        ),
                        .usage(TokenUsage(input: 320, output: 65, cachedInput: 0)),
                    ],
                    stopReason: .toolUse
                ),
                FixtureTurn(
                    events: [
                        .toolCall(
                            name: DesktopToolName.done,
                            arguments: .object([
                                "summary": .string("Opened Safari, searched for Hacker News, and opened the top post."),
                            ]),
                            id: "hyb_s1_3"
                        ),
                        .usage(TokenUsage(input: 240, output: 35, cachedInput: 0)),
                    ],
                    stopReason: .toolUse
                ),
            ]
        )

        let plannerClock = SimulatedStepClock(stepMs: 420)
        let executorClock = SimulatedStepClock(stepMs: 190)
        let planner = FixtureModelBackend(scenario: plannerScenario, id: "claude-sonnet-4-5", nowMs: { plannerClock.tick() })
        let executor = FixtureModelBackend(scenario: executorScenario, id: "qwen2.5vl:7b", nowMs: { executorClock.tick() })

        let router = HybridSplitRouter(
            planner: planner,
            executor: executor,
            plannerModel: "claude-sonnet-4-5",
            executorModel: "qwen2.5vl:7b",
            pricing: pricing,
            plannerCostTierOverride: .api,
            executorCostTierOverride: .local
        )

        let dispatcher = await makeOfflineDispatcher()
        let orchestrator = SessionOrchestrator(dispatcher: dispatcher, pricing: pricing)

        do {
            try await orchestrator.startSession(
                backend: router,
                mode: .act,
                speedProfile: .default,
                model: "claude-sonnet-4-5"
            )
            let snapshot = await orchestrator.submitUserInstruction(standardTask)
            let metrics = await router.currentMetrics()
            await orchestrator.closeSession()

            return BenchmarkRow(
                backendName: "Hybrid S2/S1 (claude-sonnet-4-5 + qwen2.5vl:7b)",
                costTier: "hybrid(api+local)",
                mode: "offline",
                turns: metrics.system2Turns + metrics.system1Turns,
                wallClockMs: max(1, snapshot.latencyMs),
                tokensIn: snapshot.tokensIn,
                tokensOut: snapshot.tokensOut,
                estimatedCostUSD: snapshot.costUSD,
                status: snapshot.phase == .completed ? "ok" : snapshot.phase.rawValue,
                notes: "S2 turns=\(metrics.system2Turns) (\(metrics.system2LatencyMs)ms), S1 turns=\(metrics.system1Turns) (\(metrics.system1LatencyMs)ms)"
            )
        } catch {
            return BenchmarkRow(
                backendName: "Hybrid S2/S1 (claude-sonnet-4-5 + qwen2.5vl:7b)",
                costTier: "hybrid(api+local)",
                mode: "offline",
                turns: 0,
                wallClockMs: 0,
                tokensIn: 0,
                tokensOut: 0,
                estimatedCostUSD: 0,
                status: "error",
                notes: "error: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Live Profiles

    private static func runLiveProfiles(settings: FreefallSettings, pricing: PricingCatalog) async -> [BenchmarkRow] {
        var rows: [BenchmarkRow] = []
        let keys = APIKeyResolver()

        // 1. Direct API (Anthropic)
        let directConfig = settings.backends.first(where: { $0.kind == .directAPI })
            ?? BackendConfig(id: "direct-api", name: "Direct API", kind: .directAPI, model: "claude-sonnet-4-5", baseURL: "https://api.anthropic.com")
        let hasDirectKey = ((try? keys.apiKey(for: .anthropic)) ?? nil)?.isEmpty == false
        if !hasDirectKey {
            rows.append(skippedRow(
                backendName: "Direct API (\(directConfig.model))",
                costTier: CostTier.api.rawValue,
                reason: "missing API key for Anthropic"
            ))
        } else if let backend = try? DirectAPIBackend(config: directConfig, keys: keys, pricing: pricing) {
            rows.append(await runLiveSingle(
                backend: backend,
                backendName: "Direct API (\(directConfig.model))",
                model: directConfig.model,
                costTier: .api,
                pricing: pricing
            ))
        } else {
            rows.append(skippedRow(
                backendName: "Direct API (\(directConfig.model))",
                costTier: CostTier.api.rawValue,
                reason: "invalid direct API configuration"
            ))
        }

        // 2. Local MLX/Ollama
        let localConfig = settings.backends.first(where: { $0.kind == .local })
            ?? BackendConfig(id: "ollama-local", name: "Local Ollama", kind: .local, model: "qwen2.5vl:7b", baseURL: "http://localhost:11434/v1")
        let localReachable = await isLocalServerReachable(baseURLString: localConfig.baseURL ?? "http://localhost:11434/v1")
        if !localReachable {
            rows.append(skippedRow(
                backendName: "Local MLX/Ollama (\(localConfig.model))",
                costTier: CostTier.local.rawValue,
                reason: "local server not reachable at \(localConfig.baseURL ?? "http://localhost:11434/v1")"
            ))
        } else if let backend = try? DirectAPIBackend(config: localConfig, keys: keys, pricing: pricing) {
            rows.append(await runLiveSingle(
                backend: backend,
                backendName: "Local MLX/Ollama (\(localConfig.model))",
                model: localConfig.model,
                costTier: .local,
                pricing: pricing
            ))
        } else {
            rows.append(skippedRow(
                backendName: "Local MLX/Ollama (\(localConfig.model))",
                costTier: CostTier.local.rawValue,
                reason: "invalid local backend configuration"
            ))
        }

        // 3 & 4. MCP-driven CLI/ACP profiles share a temporary local MCP HTTP server.
        let agyConfig = settings.backends.first(where: { $0.kind == .agyACP })
            ?? BackendConfig(id: "agy-acp", name: "agy (ACP)", kind: .agyACP, command: ["agy", "acp", "--stdio", "--dangerously-skip-permissions"], model: "gemini-4-hydrogen")
        let claudeConfig = settings.backends.first(where: { $0.kind == .claudeCLI })
            ?? BackendConfig(id: "claude-cli", name: "Claude CLI", kind: .claudeCLI, command: ["claude"], model: "sonnet", effort: "medium")

        let agyAvailable = agyConfig.command.first.map(isExecutableAvailable) ?? false
        let claudeAvailable = claudeConfig.command.first.map(isExecutableAvailable) ?? false

        var mcpServer: LocalMCPHTTPServer?
        var mcpAttachment: ACPMCPAttachment?
        var mcpDispatcher: DesktopToolDispatcher?
        if agyAvailable || claudeAvailable {
            let sharedDispatcher = await makeOfflineDispatcher()
            let server = LocalMCPHTTPServer(executor: sharedDispatcher)
            if let (port, token) = try? await server.start() {
                mcpServer = server
                mcpDispatcher = sharedDispatcher
                mcpAttachment = ACPMCPAttachment(
                    port: port,
                    token: token,
                    bridgePath: locateMCPBridgePath()
                )
            }
        }
        defer { mcpServer?.stop() }

        // 3. Antigravity ACP (agy acp)
        if agyAvailable {
            let backend = GenericACPBackend(config: agyConfig, mcpEndpoint: mcpAttachment)
            rows.append(await runLiveSingle(
                backend: backend,
                backendName: "Antigravity ACP (agy acp)",
                model: agyConfig.model,
                costTier: .subscription,
                pricing: pricing,
                dispatcher: mcpDispatcher
            ))
        } else {
            rows.append(skippedRow(
                backendName: "Antigravity ACP (agy acp)",
                costTier: CostTier.subscription.rawValue,
                reason: "agy executable not found on PATH"
            ))
        }

        // 4. Claude Code CLI (claude)
        if claudeAvailable {
            let backend = ClaudeStreamJSONBackend(config: claudeConfig, mcpEndpoint: mcpAttachment)
            rows.append(await runLiveSingle(
                backend: backend,
                backendName: "Claude Code CLI (claude)",
                model: claudeConfig.model,
                costTier: .subscription,
                pricing: pricing,
                dispatcher: mcpDispatcher
            ))
        } else {
            rows.append(skippedRow(
                backendName: "Claude Code CLI (claude)",
                costTier: CostTier.subscription.rawValue,
                reason: "claude executable not found on PATH"
            ))
        }

        // 5. Hybrid S2/S1
        if !hasDirectKey {
            rows.append(skippedRow(
                backendName: "Hybrid S2/S1 (\(directConfig.model) + \(localConfig.model))",
                costTier: "hybrid(api+local)",
                reason: "missing API key for System 2 planner"
            ))
        } else if !localReachable {
            rows.append(skippedRow(
                backendName: "Hybrid S2/S1 (\(directConfig.model) + \(localConfig.model))",
                costTier: "hybrid(api+local)",
                reason: "System 1 local server not reachable"
            ))
        } else if let planner = try? DirectAPIBackend(config: directConfig, keys: keys, pricing: pricing),
                  let executor = try? DirectAPIBackend(config: localConfig, keys: keys, pricing: pricing) {
            let router = HybridSplitRouter(
                planner: planner,
                executor: executor,
                plannerModel: directConfig.model,
                executorModel: localConfig.model,
                pricing: pricing,
                plannerCostTierOverride: .api,
                executorCostTierOverride: .local
            )
            rows.append(await runLiveSingle(
                backend: router,
                backendName: "Hybrid S2/S1 (\(directConfig.model) + \(localConfig.model))",
                model: directConfig.model,
                costTier: .api,
                costTierLabel: "hybrid(api+local)",
                pricing: pricing
            ))
        } else {
            rows.append(skippedRow(
                backendName: "Hybrid S2/S1 (\(directConfig.model) + \(localConfig.model))",
                costTier: "hybrid(api+local)",
                reason: "could not initialize planner/executor"
            ))
        }

        return rows
    }

    private static func runLiveSingle(
        backend: any ModelBackend,
        backendName: String,
        model: String,
        costTier: CostTier,
        costTierLabel: String? = nil,
        pricing: PricingCatalog,
        dispatcher: DesktopToolDispatcher? = nil
    ) async -> BenchmarkRow {
        let activeDispatcher: DesktopToolDispatcher
        if let dispatcher {
            activeDispatcher = dispatcher
        } else {
            activeDispatcher = await makeOfflineDispatcher()
        }
        let orchestrator = SessionOrchestrator(dispatcher: activeDispatcher, pricing: pricing, maxTurnsPerInstruction: 6)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            try await orchestrator.startSession(
                backend: backend,
                mode: .act,
                speedProfile: .default,
                model: model,
                costTierOverride: costTier
            )
            let snapshot = await orchestrator.submitUserInstruction(standardTask)
            await orchestrator.closeSession()
            let elapsed = elapsedMs(since: start, on: clock)

            if snapshot.phase == .error {
                return skippedRow(
                    backendName: backendName,
                    costTier: costTierLabel ?? costTier.rawValue,
                    reason: snapshot.statusText
                )
            }
            return BenchmarkRow(
                backendName: backendName,
                costTier: costTierLabel ?? costTier.rawValue,
                mode: "live",
                turns: snapshot.turnCount,
                wallClockMs: max(elapsed, snapshot.latencyMs),
                tokensIn: snapshot.tokensIn,
                tokensOut: snapshot.tokensOut,
                estimatedCostUSD: snapshot.costUSD,
                status: snapshot.phase == .completed ? "ok" : snapshot.phase.rawValue,
                notes: snapshot.lastSummary ?? snapshot.statusText
            )
        } catch {
            await orchestrator.closeSession()
            return skippedRow(
                backendName: backendName,
                costTier: costTierLabel ?? costTier.rawValue,
                reason: error.localizedDescription
            )
        }
    }

    private static func skippedRow(backendName: String, costTier: String, reason: String) -> BenchmarkRow {
        BenchmarkRow(
            backendName: backendName,
            costTier: costTier,
            mode: "live",
            turns: 0,
            wallClockMs: 0,
            tokensIn: 0,
            tokensOut: 0,
            estimatedCostUSD: 0,
            status: "skipped",
            notes: "skipped: \(reason)"
        )
    }

    // MARK: - Helpers

    private static func makeStandardScenario(
        id: String,
        inputTokens: [Int],
        outputTokens: [Int],
        cachedTokens: [Int]
    ) -> FixtureScenario {
        FixtureScenario(
            id: id,
            turns: [
                FixtureTurn(
                    expectContains: "Hacker News",
                    events: [
                        .text("Opening Safari and searching for Hacker News."),
                        .toolCall(
                            name: DesktopToolName.actBatch,
                            arguments: .object([
                                "steps": .array([
                                    .object(["action": .string("focus_app"), "bundle_id_or_name": .string("Safari")]),
                                    .object(["action": .string("hotkey"), "keys": .array([.string("cmd"), .string("l")])]),
                                    .object(["action": .string("type_text"), "text": .string("hacker news"), "submit": .bool(true)]),
                                ]),
                                "cursor_speed": .string("fast"),
                            ]),
                            id: "bench_1"
                        ),
                        .usage(TokenUsage(input: inputTokens[0], output: outputTokens[0], cachedInput: cachedTokens[0])),
                    ],
                    stopReason: .toolUse
                ),
                FixtureTurn(
                    events: [
                        .text("Highlighting and opening the top Hacker News post."),
                        .toolCall(
                            name: DesktopToolName.annotate,
                            arguments: .object([
                                "items": .array([
                                    .object([
                                        "id": .string("top-post-box"),
                                        "kind": .string("box"),
                                        "rect": .object(["x": .number(120), "y": .number(160), "width": .number(520), "height": .number(28)]),
                                        "text": .string("Top Hacker News post"),
                                    ]),
                                ]),
                                "duration_ms": .number(5000),
                            ]),
                            id: "bench_2"
                        ),
                        .toolCall(
                            name: DesktopToolName.actBatch,
                            arguments: .object([
                                "steps": .array([
                                    .object(["action": .string("click_element"), "id": .string("e1"), "button": .string("left"), "clicks": .number(1)]),
                                ]),
                                "cursor_speed": .string("fast"),
                            ]),
                            id: "bench_3"
                        ),
                        .usage(TokenUsage(input: inputTokens[1], output: outputTokens[1], cachedInput: cachedTokens[1])),
                    ],
                    stopReason: .toolUse
                ),
                FixtureTurn(
                    events: [
                        .toolCall(
                            name: DesktopToolName.done,
                            arguments: .object([
                                "summary": .string("Opened Safari, searched for Hacker News, and opened the top post."),
                            ]),
                            id: "bench_4"
                        ),
                        .usage(TokenUsage(input: inputTokens[2], output: outputTokens[2], cachedInput: cachedTokens[2])),
                    ],
                    stopReason: .toolUse
                ),
            ]
        )
    }

    private static func makeOfflineDispatcher() async -> DesktopToolDispatcher {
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
        let overlayStore = await MainActor.run { OverlayStore() }
        let executor = InputExecutor(
            poster: NoOpBenchmarkEventPoster(),
            focuser: NoOpBenchmarkAppFocuser(),
            resolver: StaticBenchmarkElementResolver(),
            sleeper: InstantBenchmarkSleeper()
        )
        return DesktopToolDispatcher(
            perception: perception,
            inputExecutor: executor,
            overlayStore: overlayStore,
            safetyEngine: SafetyPolicyEngine(settings: .defaults),
            confirmationGate: ConfirmationGate(),
            mode: .act,
            speedProfile: .default
        )
    }

    private static func locateMCPBridgePath() -> String {
        let fm = FileManager.default
        if let bundleExec = Bundle.main.executableURL {
            let candidate = bundleExec.deletingLastPathComponent().appendingPathComponent("FreefallMCPBridge").path
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let arg0URL = URL(fileURLWithPath: arg0).standardizedFileURL
            let candidate = arg0URL.deletingLastPathComponent().appendingPathComponent("FreefallMCPBridge").path
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
            return candidate
        }
        return Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("FreefallMCPBridge")
            .path ?? "FreefallMCPBridge"
    }

    private static func isExecutableAvailable(_ name: String) -> Bool {
        let fm = FileManager.default
        if name.contains("/") { return fm.isExecutableFile(atPath: name) }
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for dir in dirs where !dir.isEmpty {
            if fm.isExecutableFile(atPath: dir + "/" + name) { return true }
        }
        return false
    }

    private static func isLocalServerReachable(baseURLString: String) async -> Bool {
        guard let base = URL(string: baseURLString) else { return false }
        let probeURL = base.appendingPathComponent("models")
        var req = URLRequest(url: probeURL)
        req.timeoutInterval = 1.5
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode != nil
        } catch {
            return false
        }
    }

    private static func elapsedMs(since start: ContinuousClock.Instant, on clock: ContinuousClock) -> Int {
        let c = (clock.now - start).components
        let ms = Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}

// MARK: - Offline Benchmark Fakes

private final class SimulatedStepClock: @unchecked Sendable {
    private let lock = NSLock()
    private let stepMs: Int
    private var currentMs: Int = 0
    private var isEndRead = false

    init(stepMs: Int) {
        self.stepMs = max(1, stepMs)
    }

    /// Alternating start/end clock reads so each `sendTurn` records `stepMs` deterministically.
    func tick() -> Int {
        lock.withLock {
            if isEndRead {
                currentMs += stepMs
            }
            isEndRead.toggle()
            return currentMs
        }
    }
}

private struct NoOpBenchmarkEventPoster: EventPosting {
    func moveMouse(to point: Point) {}
    func mouseButton(_ action: ButtonAction, button: MouseButton, clickState: Int, at point: Point) {}
    func dragMouse(to point: Point, button: MouseButton) {}
    func keyEvent(keyCode: UInt16, down: Bool, flags: KeyModifiers, unicode: String?) {}
    func scroll(dx: Double, dy: Double, at point: Point) {}
}

private struct NoOpBenchmarkAppFocuser: AppFocusing {
    func focus(bundleIDOrName: String) async -> Bool { true }
    func frontmostApp() -> FrontmostApp? { FrontmostApp(name: "Safari", bundleID: "com.apple.Safari") }
}

private struct StaticBenchmarkElementResolver: Control.AXElementResolving {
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

private struct InstantBenchmarkSleeper: Sleeping {
    func sleep(ms: Int) async { await Task.yield() }
    func nowMs() -> Double { 0 }
}
