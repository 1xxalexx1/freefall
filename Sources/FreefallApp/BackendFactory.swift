import Foundation
import FreefallCore
import Backends
import Orchestrator

enum BackendFactoryError: Error, LocalizedError, Sendable {
    case backendNotFound(String)
    case hybridSplitNotConfigured(String)

    var errorDescription: String? {
        switch self {
        case .backendNotFound(let id):
            return "Backend '\(id)' not found in settings."
        case .hybridSplitNotConfigured(let reason):
            return "Hybrid S2/S1 is not configured: \(reason)"
        }
    }
}

struct ResolvedBackend: Sendable {
    let backend: any ModelBackend
    let model: String
    let effort: String?
    let costTierOverride: CostTier?
}

enum BackendFactory {
    /// Locates the sibling `FreefallMCPBridge` executable next to the running `Freefall` binary.
    static func locateMCPBridgePath() -> String {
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

    static func requiresLocalMCPServer(for config: BackendConfig) -> Bool {
        switch config.kind {
        case .agyACP, .acp, .claudeCLI:
            return true
        case .directAPI, .local, .agyCLI:
            return false
        }
    }

    static func requiresLocalMCPServer(settings: FreefallSettings, useHybridSplit: Bool) -> Bool {
        if useHybridSplit {
            let planner = settings.hybridSplit.plannerBackendID.flatMap { id in
                settings.backends.first(where: { $0.id == id })
            }
            let executor = settings.hybridSplit.executorBackendID.flatMap { id in
                settings.backends.first(where: { $0.id == id })
            }
            return (planner.map(requiresLocalMCPServer(for:)) ?? false)
                || (executor.map(requiresLocalMCPServer(for:)) ?? false)
        }
        guard let active = settings.activeBackend ?? settings.backends.first else { return false }
        return requiresLocalMCPServer(for: active)
    }

    static func makeBackend(for config: BackendConfig, mcpEndpoint: ACPMCPAttachment? = nil) throws -> any ModelBackend {
        switch config.kind {
        case .directAPI, .local:
            return try DirectAPIBackend(config: config)
        case .agyACP, .acp:
            return GenericACPBackend(config: config, mcpEndpoint: mcpEndpoint)
        case .claudeCLI:
            return ClaudeStreamJSONBackend(config: config, mcpEndpoint: mcpEndpoint)
        case .agyCLI:
            return AgyStreamJSONBackend(config: config)
        }
    }

    static func makeActiveBackend(
        settings: FreefallSettings,
        useHybridSplit: Bool,
        mcpEndpoint: ACPMCPAttachment? = nil
    ) throws -> ResolvedBackend {
        if useHybridSplit {
            guard settings.hybridSplit.enabled else {
                throw BackendFactoryError.hybridSplitNotConfigured("enable Hybrid System 2 / System 1 in Settings")
            }
            guard let plannerID = settings.hybridSplit.plannerBackendID,
                  let plannerConfig = settings.backends.first(where: { $0.id == plannerID }) else {
                throw BackendFactoryError.hybridSplitNotConfigured("choose a valid System 2 planner backend")
            }
            guard let executorID = settings.hybridSplit.executorBackendID,
                  let executorConfig = settings.backends.first(where: { $0.id == executorID }) else {
                throw BackendFactoryError.hybridSplitNotConfigured("choose a valid System 1 executor backend")
            }
            let planner = try makeBackend(for: plannerConfig, mcpEndpoint: mcpEndpoint)
            let executor = try makeBackend(for: executorConfig, mcpEndpoint: mcpEndpoint)
            let router = HybridSplitRouter(
                planner: planner,
                executor: executor,
                plannerModel: plannerConfig.model,
                executorModel: executorConfig.model,
                plannerCostTierOverride: costTier(for: plannerConfig),
                executorCostTierOverride: costTier(for: executorConfig)
            )
            return ResolvedBackend(
                backend: router,
                model: plannerConfig.model,
                effort: plannerConfig.effort,
                costTierOverride: nil
            )
        }

        guard let config = settings.activeBackend ?? settings.backends.first else {
            throw BackendFactoryError.backendNotFound(settings.activeBackendID)
        }
        let backend = try makeBackend(for: config, mcpEndpoint: mcpEndpoint)
        return ResolvedBackend(
            backend: backend,
            model: config.model,
            effort: config.effort,
            costTierOverride: costTier(for: config)
        )
    }

    private static func costTier(for config: BackendConfig) -> CostTier {
        switch config.kind {
        case .directAPI: return .api
        case .local: return .local
        case .agyACP, .claudeCLI, .agyCLI, .acp: return .subscription
        }
    }
}
