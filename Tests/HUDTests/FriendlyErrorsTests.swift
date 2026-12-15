import Testing
@testable import HUD

struct FriendlyErrorsTests {
    @Test func formatsAPIKeyErrors() {
        let result = FriendlyErrors.format("DirectAPIBackendError.missingAPIKey(env: OPENAI_API_KEY)")
        #expect(result.headline == "API key needed")
        #expect(result.detail.contains("Settings"))
    }

    @Test func formatsCLITransportAndMissingExecutableErrors() {
        let missingClaude = FriendlyErrors.format("claude executable not found in PATH")
        #expect(missingClaude.headline == "Claude CLI not found")
        #expect(missingClaude.detail.contains("Claude Code"))

        let transport = FriendlyErrors.format("BackendError.transport(connection refused to 127.0.0.1:11434)")
        #expect(transport.headline == "Couldn't reach the model")
        #expect(transport.detail.contains("internet connection"))
    }

    @Test func formatsRateLimitErrors() {
        let rateLimit = FriendlyErrors.format("HTTP 429 rate_limit_exceeded: retry after 30s")
        #expect(rateLimit.headline == "Model is temporarily busy")
        #expect(rateLimit.detail.contains("rate limit"))
    }

    @Test func formatsAccessibilityAndFrontmostErrors() {
        let ax = FriendlyErrors.format("Accessibility permission denied (AXError -25204)")
        #expect(ax.headline == "Accessibility permission needed")
        #expect(ax.detail.contains("System Settings"))

        let frontmost = FriendlyErrors.format("Refusing synthetic click because Freefall HUD is frontmost")
        #expect(frontmost.headline == "Click the app you want to control")
        #expect(frontmost.detail.contains("target app"))
    }

    @Test func fallsBackCalmlyForUnknownErrors() {
        let fallback = FriendlyErrors.format("Unexpected JSON token at byte 412")
        #expect(fallback.headline == "Something went wrong")
        #expect(fallback.detail.contains("Transcript"))
    }
}
