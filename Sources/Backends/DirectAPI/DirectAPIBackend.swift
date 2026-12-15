import Foundation
import FreefallCore

/// Streams directly against a provider HTTP API (Anthropic Messages, OpenAI-compatible Chat
/// Completions, Gemini) and keeps the conversation history for the session.
public actor DirectAPIBackend: ModelBackend {
    public enum Provider: Sendable, Equatable {
        case anthropic
        /// OpenAI, OpenRouter, Groq, Fireworks, Ollama (`http://localhost:11434/v1`), LM Studio,
        /// mlx_vlm.server, llama-server, vLLM.
        case openAICompatible(baseURL: URL)
        case gemini

        public var displayName: String {
            switch self {
            case .anthropic: return "Anthropic"
            case .gemini: return "Gemini"
            case .openAICompatible(let u): return u.host ?? "OpenAI-compatible"
            }
        }
    }

    private struct Session {
        var model: String
        var systemPrompt: String
        var tools: [ToolDefinition]
        var apiKey: String?
    }

    public nonisolated let id: String
    public nonisolated let capabilities: BackendCapabilities
    public nonisolated let provider: Provider
    public nonisolated let costTier: CostTier

    private let transport: any HTTPStreamingTransport
    private let keys: APIKeyResolver
    private let pricing: PricingCatalog
    private let nowMs: @Sendable () -> Int
    private let codec: any ProviderCodec
    private let defaultModel: String

    private var session: Session?
    private var history = ConversationHistory()
    private var inflight: Task<StreamOutcome, Error>?
    private var cancelRequested = false
    private var turnCounter = 0

    /// Dollar cost of the most recent completed turn (0 for local or unknown-price models).
    public private(set) var lastTurnCostUSD: Double = 0
    /// Dollar cost accumulated since `startSession`.
    public private(set) var sessionCostUSD: Double = 0

    public static let defaultClock: @Sendable () -> Int = { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
    public static let ollamaBaseURL = URL(string: "http://localhost:11434/v1")!
    public static let openAIBaseURL = URL(string: "https://api.openai.com/v1")!

    public init(id: String, provider: Provider, model: String,
                baseURL: URL? = nil,
                costTier: CostTier? = nil,
                transport: any HTTPStreamingTransport = URLSessionStreamingTransport(),
                keys: APIKeyResolver = APIKeyResolver(),
                pricing: PricingCatalog = .standard,
                maxOutputTokens: Int = 4096,
                nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock) {
        self.id = id
        self.provider = provider
        self.defaultModel = model
        self.transport = transport
        self.keys = keys
        self.pricing = pricing
        self.nowMs = nowMs
        let tier: CostTier
        switch provider {
        case .anthropic:
            self.codec = AnthropicCodec(baseURL: baseURL ?? AnthropicCodec.defaultBaseURL, maxTokens: maxOutputTokens)
            tier = costTier ?? .api
        case .gemini:
            self.codec = GeminiCodec(baseURL: baseURL ?? GeminiCodec.defaultBaseURL, maxTokens: maxOutputTokens)
            tier = costTier ?? .api
        case .openAICompatible(let url):
            self.codec = OpenAICodec(baseURL: url, maxTokens: maxOutputTokens)
            tier = costTier ?? (Self.isLocal(url) ? .local : .api)
        }
        self.costTier = tier
        self.capabilities = BackendCapabilities(
            supportsImages: true, supportsToolCalls: true, supportsStreaming: true, costTier: tier,
            latencyNote: tier == .local ? "local model" : "direct API streaming")
    }

    /// Builds a backend from settings. `.directAPI` picks the wire format from the base URL / model
    /// name; `.local` is always OpenAI-compatible (Ollama by default).
    public init(config: BackendConfig,
                transport: any HTTPStreamingTransport = URLSessionStreamingTransport(),
                keys: APIKeyResolver = APIKeyResolver(),
                pricing: PricingCatalog = .standard,
                maxOutputTokens: Int = 4096,
                nowMs: @escaping @Sendable () -> Int = DirectAPIBackend.defaultClock) throws {
        let (provider, base) = try Self.infer(from: config)
        self.init(id: config.id, provider: provider, model: config.model, baseURL: base,
                  costTier: config.kind == .local ? .local : nil,
                  transport: transport, keys: keys, pricing: pricing,
                  maxOutputTokens: maxOutputTokens, nowMs: nowMs)
    }

    /// Returns the provider and, for Anthropic/Gemini, an optional base-URL override (proxies).
    static func infer(from config: BackendConfig) throws -> (Provider, URL?) {
        let url = config.baseURL.flatMap { URL(string: $0) }
        if config.baseURL != nil && (url == nil || url?.host == nil) {
            throw BackendError.unsupportedConfig("invalid base URL '\(config.baseURL ?? "")'")
        }
        switch config.kind {
        case .local:
            return (.openAICompatible(baseURL: url ?? ollamaBaseURL), nil)
        case .directAPI:
            let host = url?.host?.lowercased()
            let model = config.model.lowercased()
            if let host {
                if host == "anthropic.com" || host.hasSuffix(".anthropic.com") { return (.anthropic, url) }
                if host == "googleapis.com" || host.hasSuffix(".googleapis.com") { return (.gemini, url) }
                return (.openAICompatible(baseURL: url!), nil)
            }
            if model.hasPrefix("claude") { return (.anthropic, nil) }
            if model.hasPrefix("gemini") { return (.gemini, nil) }
            return (.openAICompatible(baseURL: openAIBaseURL), nil)
        case .agyACP, .claudeCLI, .agyCLI, .acp:
            throw BackendError.unsupportedConfig("backend kind '\(config.kind.rawValue)' is not a direct API backend")
        }
    }

    static func isLocal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "0.0.0.0" || host.hasSuffix(".local")
    }

    // MARK: ModelBackend

    public func startSession(config: SessionConfig) async throws {
        inflight?.cancel()
        var apiKey: String?
        switch provider {
        case .openAICompatible(let url) where Self.isLocal(url):
            apiKey = try? keys.apiKey(for: provider)   // optional for local servers
        default:
            apiKey = try keys.apiKey(for: provider)
            if apiKey == nil { throw BackendError.missingAPIKey(provider: provider.displayName) }
        }
        let model = config.model.isEmpty ? defaultModel : config.model
        session = Session(model: model, systemPrompt: config.systemPrompt, tools: config.tools, apiKey: apiKey)
        history = ConversationHistory()
        sessionCostUSD = 0
        lastTurnCostUSD = 0
    }

    public func sendTurn(
        _ turn: TurnInput,
        onEvent: @Sendable (AgentEvent) async -> Void
    ) async throws -> TurnResult {
        guard let session else { throw BackendError.noSession }
        guard inflight == nil else { throw BackendError.turnInFlight }

        let started = nowMs()
        let snapshot = history
        var working = history
        try working.appendUser(turn)
        turnCounter += 1
        let request = try codec.makeRequest(RequestContext(
            model: session.model, systemPrompt: session.systemPrompt, tools: session.tools,
            messages: working.messages, apiKey: session.apiKey))
        history = working
        cancelRequested = false

        let (events, continuation) = AsyncStream.makeStream(of: AgentEvent.self)
        let transport = self.transport
        let decoder = codec.makeDecoder(idPrefix: "t\(turnCounter)")
        let secret = session.apiKey
        let producer = Task<StreamOutcome, Error> {
            defer { continuation.finish() }
            return try await Self.consume(request: request, transport: transport, decoder: decoder,
                                          secret: secret) { _ = continuation.yield($0) }
        }
        inflight = producer

        // Events are relayed from the producer task so `onEvent` never has to escape this call,
        // and `cancelTurn()` / task cancellation can interrupt the network read.
        let result: Result<StreamOutcome, Error> = await withTaskCancellationHandler {
            for await event in events { await onEvent(event) }
            return await producer.result
        } onCancel: {
            producer.cancel()
        }
        inflight = nil

        switch result {
        case .success(let outcome):
            if !outcome.text.isEmpty || !outcome.toolCalls.isEmpty {
                history.messages.append(.assistant(AssistantMessage(
                    text: outcome.text, toolCalls: outcome.toolCalls, signatures: outcome.signatures)))
            }
            let cost = pricing.cost(model: session.model, usage: outcome.usage, tier: costTier) ?? 0
            lastTurnCostUSD = cost
            sessionCostUSD += cost
            return TurnResult(stopReason: outcome.stopReason, usage: outcome.usage,
                              latencyMs: max(0, nowMs() - started), toolCalls: outcome.toolCalls)
        case .failure(let error):
            // A failed or cancelled turn leaves no trace, so a retry never double-sends it.
            history = snapshot
            lastTurnCostUSD = 0
            if error is CancellationError || cancelRequested || Task.isCancelled {
                return TurnResult(stopReason: .cancelled, usage: .zero, latencyMs: max(0, nowMs() - started))
            }
            throw error
        }
    }

    public func cancelTurn() async {
        cancelRequested = true
        inflight?.cancel()
    }

    public func closeSession() async {
        cancelRequested = true
        inflight?.cancel()
        session = nil
        history = ConversationHistory()
    }

    // MARK: Streaming

    private static func consume(
        request: URLRequest,
        transport: any HTTPStreamingTransport,
        decoder start: any StreamDecoder,
        secret: String?,
        emit: @Sendable (AgentEvent) -> Void
    ) async throws -> StreamOutcome {
        var decoder = start
        let status: Int
        let lines: AsyncThrowingStream<String, Error>
        do {
            (status, lines) = try await transport.stream(request)
        } catch {
            throw mapTransportError(error)
        }
        guard (200..<300).contains(status) else {
            var body = ""
            do {
                for try await line in lines {
                    body += line + "\n"
                    if body.count > 4000 { break }
                }
            } catch {}
            throw BackendError.http(status: status, body: BackendError.scrub(body, key: secret))
        }

        var parser = SSEParser()
        var done = false
        do {
            outer: for try await line in lines {
                for event in parser.feedLine(line) {
                    if event.isDone { decoder.sawDone(); done = true; break outer }
                    try decoder.handle(event, emit: emit)
                }
            }
            if !done {
                for event in parser.finish() {
                    if event.isDone { decoder.sawDone(); break }
                    try decoder.handle(event, emit: emit)
                }
            }
        } catch {
            throw mapTransportError(error)
        }
        try Task.checkCancellation()
        let outcome = try decoder.finish(emit: emit)
        emit(.usage(outcome.usage))
        return outcome
    }

    private static func mapTransportError(_ error: Error) -> Error {
        if error is BackendError || error is CancellationError { return error }
        if let u = error as? URLError, u.code == .cancelled { return CancellationError() }
        return BackendError.transport((error as? URLError)?.localizedDescription ?? String(describing: error))
    }
}
