import Testing
@testable import HUD

struct LaunchArgumentsTests {
    @Test func emptyIsDefault() {
        let a = LaunchArguments.parse([])
        #expect(a == LaunchArguments())
        #expect(a.errors.isEmpty)
    }

    @Test func parsesAllFlags() {
        let a = LaunchArguments.parse(["--demo-overlay", "--screenshot-out", "/tmp/o.png", "--snapshot-hud", "/tmp/d", "--self-test"])
        #expect(a.demoOverlay && a.selfTest)
        #expect(a.screenshotOut == "/tmp/o.png")
        #expect(a.snapshotHUD == "/tmp/d")
        #expect(a.errors.isEmpty)
    }

    @Test func missingValueIsError() {
        let a = LaunchArguments.parse(["--snapshot-hud"])
        #expect(a.errors == ["--snapshot-hud requires a value"])
        let b = LaunchArguments.parse(["--snapshot-hud", "--self-test"])
        #expect(b.snapshotHUD == nil)
        #expect(b.errors.count == 1)
    }

    @Test func unknownAndDependentFlags() {
        #expect(LaunchArguments.parse(["--bogus"]).errors == ["Unknown argument: --bogus"])
        #expect(LaunchArguments.parse(["--screenshot-out", "/tmp/x.png"]).errors == ["--screenshot-out requires --demo-overlay"])
        #expect(LaunchArguments.parse(["--live"]).errors == ["--live requires --benchmark"])
    }

    @Test func parsesFixtureFlag() {
        let a = LaunchArguments.parse(["--fixture", "Tests/Fixtures/safari_hn_scenario.json"])
        #expect(a.fixturePath == "Tests/Fixtures/safari_hn_scenario.json")
        #expect(a.errors.isEmpty)

        let missing = LaunchArguments.parse(["--fixture"])
        #expect(missing.fixturePath == nil)
        #expect(missing.errors == ["--fixture requires a value"])
    }

    @Test func parsesMCPStdioAndBenchmarkFlags() {
        let mcp = LaunchArguments.parse(["--mcp-stdio"])
        #expect(mcp.mcpStdio)
        #expect(mcp.errors.isEmpty)

        let bench = LaunchArguments.parse(["--benchmark"])
        #expect(bench.benchmark && !bench.live)
        #expect(bench.errors.isEmpty)

        let benchLive = LaunchArguments.parse(["--benchmark", "--live"])
        #expect(benchLive.benchmark && benchLive.live)
        #expect(benchLive.errors.isEmpty)
    }
}
