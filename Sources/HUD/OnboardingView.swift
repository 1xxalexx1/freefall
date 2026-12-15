import AppKit
import SwiftUI
import Control

extension PermissionKind {
    var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen Recording"
        case .microphone: return "Microphone"
        case .speechRecognition: return "Speech Recognition"
        }
    }

    var reason: String {
        switch self {
        case .accessibility: return "See buttons on screen, click and type for you, and pause when you move your mouse."
        case .screenRecording: return "Take temporary screenshots when an app doesn’t expose its buttons."
        case .microphone: return "Voice input. Optional; only active while you’re listening."
        case .speechRecognition: return "Transcribe your voice privately on this Mac."
        }
    }

    var identifierSuffix: String {
        switch self {
        case .accessibility: return "accessibility"
        case .screenRecording: return "screenRecording"
        case .microphone: return "microphone"
        case .speechRecognition: return "speechRecognition"
        }
    }
}

public struct OnboardingView: View {
    public static let width: CGFloat = 520

    private let provider: any PermissionProviding
    private let openSettings: @MainActor (URL) -> Void
    @State private var statuses: [PermissionKind: PermissionStatus]

    public init(
        provider: any PermissionProviding,
        openSettings: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.provider = provider
        self.openSettings = openSettings
        _statuses = State(initialValue: provider.allStatuses())
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: FreefallTheme.Spacing.lg) {
            VStack(alignment: .leading, spacing: FreefallTheme.Spacing.xs) {
                Text("Permissions")
                    .font(FreefallTheme.Typography.heading)
                    .foregroundStyle(FreefallTheme.Colors.textPrimary)
                    .accessibilityIdentifier("onboarding.title")
                Text("Freefall needs a few macOS permissions. Nothing is recorded or stored.")
                    .font(FreefallTheme.Typography.body)
                    .foregroundStyle(FreefallTheme.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                ForEach(Array(PermissionKind.allCases.enumerated()), id: \.element) { index, kind in
                    if index > 0 {
                        Rectangle()
                            .fill(FreefallTheme.Colors.divider)
                            .frame(height: 1)
                            .padding(.leading, 46)
                    }
                    row(kind)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.03))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(FreefallTheme.Colors.hairline, lineWidth: 0.5)
                    )
            )
        }
        .padding(FreefallTheme.Spacing.xl)
        .frame(width: Self.width, alignment: .leading)
        .background(FreefallTheme.Colors.surfaceHUD)
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("onboarding.root")
        .task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func refresh() {
        let latest = provider.allStatuses()
        if latest != statuses { statuses = latest }
    }

    private func row(_ kind: PermissionKind) -> some View {
        let status = statuses[kind] ?? .notDetermined
        let statusColor = color(status)

        return HStack(alignment: .center, spacing: FreefallTheme.Spacing.md) {
            Image(systemName: icon(status))
                .foregroundStyle(statusColor)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 22)
                .accessibilityIdentifier("onboarding.\(kind.identifierSuffix).icon")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: FreefallTheme.Spacing.sm) {
                    Text(kind.title)
                        .font(FreefallTheme.Typography.bodySemibold)
                        .foregroundStyle(FreefallTheme.Colors.textPrimary)
                        .fixedSize(horizontal: true, vertical: false)

                    Text(label(status))
                        .font(FreefallTheme.Typography.microSemibold)
                        .foregroundStyle(statusColor)
                        .fixedSize()
                        .accessibilityIdentifier("onboarding.\(kind.identifierSuffix).status")
                }

                Text(kind.reason)
                    .font(FreefallTheme.Typography.control)
                    .foregroundStyle(FreefallTheme.Colors.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: FreefallTheme.Spacing.xs) {
                FreefallPillButton(
                    tone: .accent(FreefallTheme.Colors.accentSky),
                    isActive: status != .granted,
                    isDisabled: status == .granted
                ) {
                    Task {
                        _ = await provider.request(kind)
                        refresh()
                        openSettings(kind.settingsURL)
                    }
                } label: {
                    Text("Request")
                        .font(FreefallTheme.Typography.controlSemibold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .fixedSize()
                }
                .accessibilityIdentifier("onboarding.\(kind.identifierSuffix).request")

                FreefallGhostButton {
                    openSettings(kind.settingsURL)
                } label: {
                    Text("Open Settings")
                        .font(FreefallTheme.Typography.control)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .fixedSize()
                }
                .accessibilityIdentifier("onboarding.\(kind.identifierSuffix).settings")
            }
            .fixedSize()
        }
        .padding(.horizontal, FreefallTheme.Spacing.md)
        .padding(.vertical, FreefallTheme.Spacing.md)
    }

    private func icon(_ s: PermissionStatus) -> String {
        switch s {
        case .granted: return "checkmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        case .notDetermined: return "questionmark.circle.fill"
        }
    }

    private func color(_ s: PermissionStatus) -> Color {
        switch s {
        case .granted: return FreefallTheme.Colors.accentEmerald
        case .denied: return FreefallTheme.Colors.accentCoral
        case .notDetermined: return FreefallTheme.Colors.accentAmber
        }
    }

    private func label(_ s: PermissionStatus) -> String {
        switch s {
        case .granted: return "Granted"
        case .denied: return "Not granted"
        case .notDetermined: return "Not asked yet"
        }
    }
}
