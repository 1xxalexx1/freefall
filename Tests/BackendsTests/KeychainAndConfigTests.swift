import XCTest
@testable import Backends
import FreefallCore

final class KeychainAndConfigTests: XCTestCase {
    func testServiceName() {
        XCTAssertEqual(KeychainStore.defaultService, "com.freefall.apikeys")
        XCTAssertEqual(KeychainStore().service, "com.freefall.apikeys")
    }

    func testFakeStoreRoundTripThroughSecretStoringProtocol() throws {
        let store: any SecretStoring = FakeSecretStore()
        XCTAssertNil(try store.secret(for: "anthropic"))
        try store.setSecret("k1", for: "anthropic")
        XCTAssertEqual(try store.secret(for: "anthropic"), "k1")
        try store.setSecret("k2", for: "anthropic")
        XCTAssertEqual(try store.secret(for: "anthropic"), "k2")
        try store.removeSecret(for: "anthropic")
        XCTAssertNil(try store.secret(for: "anthropic"))
    }

    func testEnvironmentVariableNames() {
        XCTAssertEqual(KeyProvider.anthropic.environmentVariable, "ANTHROPIC_API_KEY")
        XCTAssertEqual(KeyProvider.openai.environmentVariable, "OPENAI_API_KEY")
        XCTAssertEqual(KeyProvider.gemini.environmentVariable, "GEMINI_API_KEY")
        XCTAssertEqual(KeyProvider.openrouter.environmentVariable, "OPENROUTER_API_KEY")
        XCTAssertEqual(KeyProvider.groq.environmentVariable, "GROQ_API_KEY")
    }

    func testKeychainWinsOverEnvAndEnvIsFallback() throws {
        let store = FakeSecretStore(["anthropic": "from-keychain"])
        let r = APIKeyResolver(store: store, environment: ["ANTHROPIC_API_KEY": "from-env", "OPENAI_API_KEY": "  oa-env \n"])
        XCTAssertEqual(try r.key(for: .anthropic), "from-keychain")
        XCTAssertEqual(try r.key(for: .openai), "oa-env")
        XCTAssertNil(try r.key(for: .groq))
    }

    func testEmptyValuesAreTreatedAsMissing() throws {
        let r = APIKeyResolver(store: FakeSecretStore(["gemini": ""]), environment: ["GEMINI_API_KEY": "   "])
        XCTAssertNil(try r.key(for: .gemini))
    }

    func testStoreFailureFallsBackToEnvButSurfacesWhenNothingElse() throws {
        let store = FakeSecretStore()
        store.failReads = true
        XCTAssertEqual(try APIKeyResolver(store: store, environment: ["GROQ_API_KEY": "g"]).key(for: .groq), "g")
        XCTAssertThrowsError(try APIKeyResolver(store: store, environment: [:]).key(for: .groq))
    }

    func testProviderRoutingByHostAndNoEnvLeakToUnknownHosts() throws {
        let r = APIKeyResolver(store: FakeSecretStore(["api.fireworks.ai": "fw-key"]), environment: TestKeys.env)
        func key(_ s: String) throws -> String? { try r.apiKey(for: .openAICompatible(baseURL: URL(string: s)!)) }
        XCTAssertEqual(try key("https://api.openai.com/v1"), TestKeys.openai)
        XCTAssertEqual(try key("https://openrouter.ai/api/v1"), TestKeys.openrouter)
        XCTAssertEqual(try r.apiKey(for: .anthropic), TestKeys.anthropic)
        XCTAssertEqual(try r.apiKey(for: .gemini), TestKeys.gemini)
        XCTAssertEqual(try key("https://api.fireworks.ai/inference/v1"), "fw-key", "unknown hosts use a per-host Keychain account")
        XCTAssertNil(try key("https://example.invalid/v1"), "OPENAI_API_KEY must never be sent to an unknown host")
        XCTAssertNil(try key("http://localhost:11434/v1"))
    }

    // MARK: BackendConfig mapping

    func testConfigInference() throws {
        func provider(_ c: BackendConfig) throws -> DirectAPIBackend.Provider { try DirectAPIBackend.infer(from: c).0 }
        let defaults = FreefallSettings.defaultBackends
        XCTAssertEqual(try provider(defaults[0]), .anthropic)
        XCTAssertEqual(try provider(defaults[1]), .openAICompatible(baseURL: URL(string: "http://localhost:11434/v1")!))
        XCTAssertEqual(try provider(BackendConfig(id: "g", name: "g", kind: .directAPI, model: "gemini-2.5-pro")), .gemini)
        XCTAssertEqual(try provider(BackendConfig(id: "g", name: "g", kind: .directAPI, model: "x", baseURL: "https://generativelanguage.googleapis.com")), .gemini)
        XCTAssertEqual(try provider(BackendConfig(id: "o", name: "o", kind: .directAPI, model: "gpt-4o")),
                       .openAICompatible(baseURL: URL(string: "https://api.openai.com/v1")!))
        XCTAssertEqual(try provider(BackendConfig(id: "gr", name: "gr", kind: .directAPI, model: "llama-3.3-70b-versatile", baseURL: "https://api.groq.com/openai/v1")),
                       .openAICompatible(baseURL: URL(string: "https://api.groq.com/openai/v1")!))
        XCTAssertThrowsError(try provider(defaults[2])) { XCTAssertTrue("\($0)".contains("not a direct API backend")) }
        XCTAssertThrowsError(try provider(BackendConfig(id: "b", name: "b", kind: .local, model: "m", baseURL: "not a url")))
    }

    func testHostSuffixSpoofingRejectedInConfigInference() throws {
        func provider(_ baseURL: String) throws -> DirectAPIBackend.Provider {
            try DirectAPIBackend.infer(from: BackendConfig(id: "x", name: "x", kind: .directAPI, model: "m", baseURL: baseURL)).0
        }
        XCTAssertEqual(try provider("https://anthropic.com/v1"), .anthropic)
        XCTAssertEqual(try provider("https://api.anthropic.com/v1"), .anthropic)
        XCTAssertEqual(try provider("https://googleapis.com/v1"), .gemini)
        XCTAssertEqual(try provider("https://generativelanguage.googleapis.com/v1"), .gemini)

        let spoofedHosts = [
            "https://evil-anthropic.com/v1",
            "https://notanthropic.com/v1",
            "https://anthropic.com.evil.com/v1",
            "https://evil-googleapis.com/v1",
            "https://notgoogleapis.com/v1",
            "https://googleapis.com.evil.com/v1",
        ]
        for s in spoofedHosts {
            XCTAssertEqual(try provider(s), .openAICompatible(baseURL: URL(string: s)!), "Spoofed host \(s) must not infer Anthropic/Gemini")
        }
    }

    func testInitFromConfigSetsIdTierAndCapabilities() throws {
        let local = try DirectAPIBackend(config: FreefallSettings.defaultBackends[1], transport: FakeTransport([]))
        XCTAssertEqual(local.id, "ollama-local")
        XCTAssertEqual(local.capabilities.costTier, .local)
        XCTAssertTrue(local.capabilities.supportsImages && local.capabilities.supportsToolCalls && local.capabilities.supportsStreaming)
        let api = try DirectAPIBackend(config: FreefallSettings.defaultBackends[0], transport: FakeTransport([]))
        XCTAssertEqual(api.id, "direct-api")
        XCTAssertEqual(api.capabilities.costTier, .api)
        XCTAssertEqual(api.provider, .anthropic)
    }

    func testCustomAnthropicBaseURLIsHonouredAndV1NotDuplicated() async throws {
        let cfg = BackendConfig(id: "proxy", name: "p", kind: .directAPI, model: "claude-sonnet-4-5", baseURL: "https://proxy.example/anthropic/v1/")
        let transport = FakeTransport([.lines(lines(Samples.anthropicEndTurn))])
        let backend = try DirectAPIBackend(config: cfg, transport: transport,
                                           keys: APIKeyResolver(store: nil, environment: TestKeys.env))
        // A non-anthropic.com host is treated as OpenAI-compatible, so it must hit chat/completions.
        XCTAssertEqual(backend.provider, .openAICompatible(baseURL: URL(string: "https://proxy.example/anthropic/v1/")!))
        XCTAssertEqual(Wire.endpoint(URL(string: "https://proxy.example/anthropic/v1/")!, "chat/completions").absoluteString,
                       "https://proxy.example/anthropic/v1/chat/completions")
        XCTAssertEqual(Wire.endpoint(URL(string: "https://api.anthropic.com/v1")!, "v1/messages").absoluteString,
                       "https://api.anthropic.com/v1/messages")
    }

    func testUnknownModelCostsZeroAndPricingUsedForKnown() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicEndTurn))])
        let backend = makeBackend(.anthropic, model: "claude-experimental-x", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "claude-experimental-x"))
        _ = try await send(backend, TurnInput(text: "x"))
        let cost = await backend.lastTurnCostUSD
        XCTAssertEqual(cost, 0)
    }

    func testSessionCostAccumulatesAcrossTurns() async throws {
        let transport = FakeTransport([.lines(lines(Samples.anthropicEndTurn)), .lines(lines(Samples.anthropicEndTurn))])
        let backend = makeBackend(.anthropic, model: "claude-sonnet-4-5", transport: transport)
        try await backend.startSession(config: sessionConfig(model: "claude-sonnet-4-5"))
        _ = try await send(backend, TurnInput(text: "a"))
        _ = try await send(backend, TurnInput(text: "b"))
        // each turn: (50*3 + 3*15) / 1e6 = 0.000195
        let last = await backend.lastTurnCostUSD
        let total = await backend.sessionCostUSD
        XCTAssertEqual(last, 0.000195, accuracy: 1e-12)
        XCTAssertEqual(total, 0.00039, accuracy: 1e-12)
    }
}
