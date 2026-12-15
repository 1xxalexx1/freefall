import XCTest
@testable import FreefallCore

final class PricingTests: XCTestCase {
    func testKnownModelCost() throws {
        let usage = TokenUsage(input: 1_000_000, output: 500_000, cachedInput: 2_000_000)
        let cost = try XCTUnwrap(PricingCatalog.standard.cost(model: "claude-sonnet-4-5", usage: usage))
        XCTAssertEqual(cost, 3 + 7.5 + 0.6, accuracy: 1e-9)
    }

    func testUnknownModelIsNil() {
        XCTAssertNil(PricingCatalog.standard.cost(model: "mystery-1", usage: TokenUsage(input: 1)))
        XCTAssertNil(PricingCatalog.standard.cost(model: "mystery-1", usage: TokenUsage(input: 1), tier: .api))
    }

    func testLocalAndSubscriptionAreFree() {
        let u = TokenUsage(input: 9_999_999, output: 9_999_999)
        XCTAssertEqual(PricingCatalog.standard.cost(model: "anything", usage: u, tier: .local), 0)
        XCTAssertEqual(PricingCatalog.standard.cost(model: "claude-opus-4-5", usage: u, tier: .subscription), 0)
    }

    func testProvidersPresent() {
        for id in ["claude-haiku-4-5", "gpt-4o", "gemini-2.5-flash", "llama-3.3-70b-versatile", "anthropic/claude-sonnet-4.5"] {
            XCTAssertNotNil(PricingCatalog.standard.price(for: id), id)
        }
    }
}
