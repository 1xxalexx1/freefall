// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Freefall",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Freefall", targets: ["FreefallApp"]),
        .executable(name: "FreefallMCPBridge", targets: ["FreefallMCPBridge"]),
    ],
    targets: [
        .target(name: "FreefallCore", dependencies: [], path: "Sources/FreefallCore"),
        .target(name: "Safety", dependencies: ["FreefallCore"], path: "Sources/Safety"),
        .target(name: "Perception", dependencies: ["FreefallCore", "Safety"], path: "Sources/Perception"),
        .target(name: "Control", dependencies: ["FreefallCore", "Safety"], path: "Sources/Control"),
        .target(name: "Overlay", dependencies: ["FreefallCore"], path: "Sources/Overlay"),
        .target(name: "MCP", dependencies: ["FreefallCore"], path: "Sources/MCP"),
        .target(name: "Backends", dependencies: ["FreefallCore", "MCP"], path: "Sources/Backends"),
        .target(name: "Voice", dependencies: ["FreefallCore"], path: "Sources/Voice"),
        .target(name: "Orchestrator", dependencies: ["FreefallCore", "Safety", "Perception", "Control", "Overlay", "MCP", "Backends", "Voice"], path: "Sources/Orchestrator"),
        .target(name: "HUD", dependencies: ["FreefallCore", "Safety", "Control", "Overlay", "MCP", "Backends", "Voice", "Orchestrator"], path: "Sources/HUD"),
        .executableTarget(name: "FreefallApp", dependencies: ["FreefallCore", "Safety", "Perception", "Control", "Overlay", "MCP", "Backends", "Voice", "Orchestrator", "HUD"], path: "Sources/FreefallApp"),
        .executableTarget(name: "FreefallMCPBridge", dependencies: ["FreefallCore", "MCP"], path: "Sources/FreefallMCPBridge"),
        .testTarget(name: "FreefallCoreTests", dependencies: ["FreefallCore"], path: "Tests/FreefallCoreTests"),
        .testTarget(name: "SafetyTests", dependencies: ["Safety", "FreefallCore"], path: "Tests/SafetyTests"),
        .testTarget(name: "PerceptionTests", dependencies: ["Perception", "FreefallCore", "Safety"], path: "Tests/PerceptionTests"),
        .testTarget(name: "ControlTests", dependencies: ["Control", "FreefallCore", "Safety"], path: "Tests/ControlTests"),
        .testTarget(name: "HUDTests", dependencies: ["HUD", "FreefallCore", "Overlay", "Control"], path: "Tests/HUDTests"),
        .testTarget(name: "OverlayTests", dependencies: ["Overlay", "FreefallCore"], path: "Tests/OverlayTests"),
        .testTarget(name: "MCPTests", dependencies: ["MCP", "FreefallCore"], path: "Tests/MCPTests"),
        .testTarget(name: "BackendsTests", dependencies: ["Backends", "MCP", "FreefallCore"], path: "Tests/BackendsTests"),
        .testTarget(name: "VoiceTests", dependencies: ["Voice", "FreefallCore"], path: "Tests/VoiceTests"),
        .testTarget(name: "OrchestratorTests", dependencies: ["Orchestrator", "FreefallCore", "Safety", "Perception", "Control", "Overlay", "MCP", "Backends", "Voice"], path: "Tests/OrchestratorTests"),
    ]
)
