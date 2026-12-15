import Foundation
import Testing
@testable import Orchestrator

struct BenchmarkRunnerTests {
    @Test func offlineBenchmarkReturnsAllFiveProfilesWithValidCostsAndJSON() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let report = await BenchmarkRunner.run(live: false)
        let elapsed = clock.now - start

        #expect(report.mode == "offline")
        #expect(report.rows.count == 5)
        #expect(elapsed < .seconds(2))

        for row in report.rows {
            #expect(row.status == "ok")
            #expect(row.turns == 3)
            #expect(row.wallClockMs > 0)
            #expect(row.tokensIn > 0)
            #expect(row.tokensOut > 0)
        }

        // Direct API should have a positive metered cost.
        let direct = try #require(report.rows.first { $0.backendName.contains("Direct API") })
        #expect(direct.estimatedCostUSD > 0)

        // Local and subscription backends must be $0 marginal cost.
        let local = try #require(report.rows.first { $0.backendName.contains("Local MLX/Ollama") })
        #expect(local.estimatedCostUSD == 0)

        let agy = try #require(report.rows.first { $0.backendName.contains("Antigravity ACP") })
        #expect(agy.estimatedCostUSD == 0)

        let claude = try #require(report.rows.first { $0.backendName.contains("Claude Code CLI") })
        #expect(claude.estimatedCostUSD == 0)

        // Hybrid S2/S1 should cost less than pure Direct API while still > $0.
        let hybrid = try #require(report.rows.first { $0.backendName.contains("Hybrid S2/S1") })
        #expect(hybrid.estimatedCostUSD > 0)
        #expect(hybrid.estimatedCostUSD < direct.estimatedCostUSD)

        // Markdown rendering includes table + extractable fenced JSON block.
        let markdown = report.renderMarkdown()
        #expect(markdown.contains("| Backend | Cost Tier |"))
        #expect(markdown.contains("```json\n"))
        #expect(markdown.hasSuffix("\n```"))

        let jsonRangeStart = try #require(markdown.range(of: "```json\n"))
        let afterFence = markdown[jsonRangeStart.upperBound...]
        let jsonRangeEnd = try #require(afterFence.range(of: "\n```"))
        let jsonString = String(afterFence[..<jsonRangeEnd.lowerBound])
        let decoded = try JSONDecoder().decode(BenchmarkReport.self, from: Data(jsonString.utf8))
        #expect(decoded == report)
    }
}
