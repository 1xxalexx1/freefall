import Foundation

/// USD per million tokens. `input` excludes cached tokens (they are billed at `cachedInput`).
public struct ModelPrice: Sendable, Equatable, Codable {
    public var input: Double
    public var output: Double
    public var cachedInput: Double
    public init(input: Double, output: Double, cachedInput: Double) {
        self.input = input; self.output = output; self.cachedInput = cachedInput
    }
    public static let free = ModelPrice(input: 0, output: 0, cachedInput: 0)
}

/// Approximate list prices; update as providers change them.
public struct PricingCatalog: Sendable, Equatable {
    public var prices: [String: ModelPrice]
    public init(prices: [String: ModelPrice]) { self.prices = prices }

    public static let standard = PricingCatalog(prices: {
        let sonnet = ModelPrice(input: 3, output: 15, cachedInput: 0.30)
        let opus = ModelPrice(input: 5, output: 25, cachedInput: 0.50)
        let haiku = ModelPrice(input: 1, output: 5, cachedInput: 0.10)
        let gpt4o = ModelPrice(input: 2.5, output: 10, cachedInput: 1.25)
        let gpt4oMini = ModelPrice(input: 0.15, output: 0.60, cachedInput: 0.075)
        let geminiPro = ModelPrice(input: 1.25, output: 10, cachedInput: 0.31)
        let geminiFlash = ModelPrice(input: 0.30, output: 2.50, cachedInput: 0.075)
        let llama70 = ModelPrice(input: 0.59, output: 0.79, cachedInput: 0.59)
        let llama8 = ModelPrice(input: 0.05, output: 0.08, cachedInput: 0.05)
        return [
            "claude-sonnet-4-5": sonnet, "anthropic/claude-sonnet-4.5": sonnet,
            "claude-opus-4-5": opus, "anthropic/claude-opus-4.5": opus,
            "claude-haiku-4-5": haiku, "anthropic/claude-haiku-4.5": haiku,
            "gpt-4o": gpt4o, "openai/gpt-4o": gpt4o,
            "gpt-4o-mini": gpt4oMini, "openai/gpt-4o-mini": gpt4oMini,
            "gemini-2.5-pro": geminiPro, "google/gemini-2.5-pro": geminiPro,
            "gemini-2.5-flash": geminiFlash, "google/gemini-2.5-flash": geminiFlash,
            "llama-3.3-70b-versatile": llama70, "llama-3.1-8b-instant": llama8,
        ]
    }())

    public func price(for model: String) -> ModelPrice? { prices[model] }

    /// Cost in USD, or nil for an unknown model.
    public func cost(model: String, usage: TokenUsage) -> Double? {
        guard let p = prices[model] else { return nil }
        return Self.compute(p, usage)
    }

    /// Local and subscription backends cost nothing; API backends use the catalog.
    public func cost(model: String, usage: TokenUsage, tier: CostTier) -> Double? {
        switch tier {
        case .local, .subscription: return 0
        case .api: return cost(model: model, usage: usage)
        }
    }

    private static func compute(_ p: ModelPrice, _ u: TokenUsage) -> Double {
        (Double(u.input) * p.input + Double(u.output) * p.output + Double(u.cachedInput) * p.cachedInput) / 1_000_000
    }
}
