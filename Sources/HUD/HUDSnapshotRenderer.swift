import AppKit
import SwiftUI
import FreefallCore
import Control

public enum HUDSnapshotError: Error, Sendable, Equatable {
    case renderingFailed(String)
    case writeFailed(String)
}

/// Permission provider with fixed statuses, used for the onboarding snapshot.
struct StaticPermissionProvider: PermissionProviding {
    var table: [PermissionKind: PermissionStatus]
    func status(for kind: PermissionKind) -> PermissionStatus { table[kind] ?? .notDetermined }
    func request(_ kind: PermissionKind) async -> PermissionStatus { status(for: kind) }
}

@MainActor
public enum HUDSnapshotRenderer {
    public static let stateNames = [
        "idle", "listening", "acting", "paused", "confirmation", "onboarding", "settings", "comms", "bubble", "bubble_long"
    ]

    /// Renders `HUDPillView` for `state` on a neutral backdrop.
    public static func pngData(for state: HUDState) throws -> Data {
        try pngData(of: HUDPillView(state: state, useMaterial: false), width: HUDPillView.width)
    }

    public static func commsPNGData(for state: HUDState) throws -> Data {
        try pngData(of: HUDCommsView(state: state, useMaterial: false), width: HUDCommsView.width)
    }

    public static func bubblePNGData(for bubble: HUDBubble) throws -> Data {
        let measured = HUDBubbleLayout.measure(text: bubble.text)
        return try pngData(of: HUDBubbleView(bubble: bubble, useMaterial: false), width: measured.size.width)
    }

    public static func onboardingPNGData(provider: any PermissionProviding) throws -> Data {
        try pngData(of: OnboardingView(provider: provider), width: OnboardingView.width)
    }

    public static func settingsPNGData(viewModel: SettingsViewModel) throws -> Data {
        let provider = StaticPermissionProvider(table: [
            .accessibility: .granted, .screenRecording: .granted,
            .microphone: .granted, .speechRecognition: .notDetermined,
        ])
        let view = SettingsView(viewModel: viewModel, permissionProvider: provider)
        return try pngData(of: view, width: SettingsView.windowWidth)
    }

    /// Writes idle/listening/acting/paused/confirmation/onboarding/settings/comms/bubble PNGs; returns the URLs in that order.
    @discardableResult
    public static func renderAllStates(to dir: URL) throws -> [URL] {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw HUDSnapshotError.writeFailed("\(dir.path): \(error.localizedDescription)")
        }
        var outputs: [String: Data] = [:]
        for name in stateNames where name != "onboarding" && name != "settings" && name != "comms" && name != "bubble" && name != "bubble_long" {
            outputs[name] = try pngData(for: sampleState(named: name))
        }
        let provider = StaticPermissionProvider(table: [
            .accessibility: .granted, .screenRecording: .denied,
            .microphone: .notDetermined, .speechRecognition: .notDetermined,
        ])
        outputs["onboarding"] = try onboardingPNGData(provider: provider)
        outputs["settings"] = try settingsPNGData(viewModel: sampleSettingsViewModel())
        outputs["comms"] = try commsPNGData(for: sampleCommsState())
        outputs["bubble"] = try bubblePNGData(for: sampleBubble())
        outputs["bubble_long"] = try bubblePNGData(for: sampleLongBubble())

        var urls: [URL] = []
        for name in stateNames {
            guard let data = outputs[name] else { continue }
            let url = dir.appendingPathComponent("\(name).png")
            do { try data.write(to: url) } catch {
                throw HUDSnapshotError.writeFailed("\(url.path): \(error.localizedDescription)")
            }
            urls.append(url)
        }
        return urls
    }

    static func sampleState(named name: String) -> HUDState {
        let s = HUDState()
        s.backendChoices = HUDBackendChoice.choices(from: .defaults)
        s.setActiveBackend(id: "direct-api")
        s.hybridSplitAvailable = true
        switch name {
        case "listening":
            s.setPhase(.listening)
            s.micActive = true
            s.audioLevels = (0..<16).map { Float(0.15 + 0.8 * abs(sin(Double($0) * 0.7))) }
            s.partialTranscript = "open Safari and search for Hacker News"
        case "acting":
            s.setPhase(.acting, status: "Clicking “Search” in Safari")
            s.updateUsage(costUSD: 0.0123, latencyMs: 842, tokensIn: 5120, tokensOut: 310)
            s.selectBackend(id: HUDState.hybridSplitID)
            s.hasUnreadComms = true
        case "paused":
            s.setPhase(.acting)
            s.updateUsage(costUSD: 0.0123, latencyMs: 842)
            s.pauseForHuman()
        case "confirmation":
            s.updateUsage(costUSD: 0.0207, latencyMs: 911)
            s.requestConfirmation(HUDConfirmation(
                summary: "Send email to jordan@example.com?",
                risk: .high,
                details: "Mail will send “Quarterly report” with 1 attachment. This cannot be undone.",
                countdown: 3))
        default:
            break
        }
        return s
    }

    static func sampleCommsState() -> HUDState {
        let s = HUDState()
        s.setCommsVisible(true)
        s.appendMessage(HUDMessage(
            role: .user,
            text: "Open Excalidraw and draw a flowchart for the perception pipeline"
        ))
        s.appendMessage(HUDMessage(
            role: .assistant,
            text: "I opened Excalidraw and laid out the hybrid perception flowchart across four connected stages: AX Tree Pass (<15ms), Delta Vision Check, Canvas / SoM Fallback, and Action Batch Executor. Each box is labeled and linked left-to-right so you can adjust spacing or export directly to PNG.",
            steps: ["Focused Excalidraw", "Observed window", "Created 4 nodes", "Connected arrows"]
        ))
        s.appendMessage(HUDMessage(
            role: .user,
            text: "Highlight the safety gate before execution"
        ))
        s.appendMessage(HUDMessage(
            role: .assistant,
            text: "Adding an amber Safety Policy Gate diamond right before Action Batch Executor so medium and high-risk actions clearly branch to confirmation…",
            steps: ["Selected diamond tool", "Labeling Safety Gate"],
            isStreaming: true
        ))
        return s
    }

    static func sampleBubble() -> HUDBubble {
        HUDBubble(text: "Opened Safari and loaded Hacker News. The top story is ready whenever you are.")
    }

    static func sampleLongBubble() -> HUDBubble {
        HUDBubble(
            text: "I checked your calendar for tomorrow and found two overlapping meetings at 2:00 PM. I drafted a polite reschedule note to Jordan suggesting 3:30 PM instead, and highlighted the Send button on screen so you can review it before sending."
        )
    }

    /// Settings view model sample with no secret store so snapshots never touch the Keychain.
    static func sampleSettingsViewModel() -> SettingsViewModel {
        let vm = SettingsViewModel(settings: .defaults, secrets: nil)
        vm.newACPName = "my-acp-agent"
        return vm
    }

    // MARK: rendering

    private static func pngData<V: View>(of content: V, width: CGFloat) throws -> Data {
        _ = NSApplication.shared
        let padding: CGFloat = 24
        let framed = content
            .padding(padding)
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.16, green: 0.21, blue: 0.30),
                        Color(red: 0.24, green: 0.19, blue: 0.29),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        let hosting = NSHostingView(rootView: framed)
        hosting.frame = NSRect(x: 0, y: 0, width: width + padding * 2, height: 10)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        let size = NSSize(width: width + padding * 2, height: max(fitted.height, 40))
        window.setContentSize(size)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            throw HUDSnapshotError.renderingFailed("no bitmap representation")
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw HUDSnapshotError.renderingFailed("PNG encoding failed")
        }
        return data
    }
}
