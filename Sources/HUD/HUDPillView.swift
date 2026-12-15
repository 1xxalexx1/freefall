import SwiftUI
import FreefallCore

extension HUDPhase {
    var dotColor: Color {
        switch self {
        case .idle: return FreefallTheme.Colors.textSecondary
        case .listening: return FreefallTheme.Colors.accentSky
        case .observing, .thinking: return FreefallTheme.Colors.accentIndigo
        case .acting, .completed: return FreefallTheme.Colors.accentEmerald
        case .awaitingConfirmation, .pausedByHuman: return FreefallTheme.Colors.accentAmber
        case .guiding: return FreefallTheme.Colors.accentSky
        case .error: return FreefallTheme.Colors.accentCoral
        }
    }

    var symbolName: String {
        switch self {
        case .idle: return "sparkle"
        case .listening: return "waveform"
        case .observing, .thinking, .acting, .guiding: return "sparkle"
        case .awaitingConfirmation, .pausedByHuman: return "pause.circle"
        case .completed: return "checkmark.circle"
        case .error: return "exclamationmark.circle"
        }
    }
}

extension AgentMode {
    var label: String { self == .act ? "Act" : "Guide" }
}

extension SpeedProfile {
    var label: String {
        switch self {
        case .careful: return "Careful"
        case .default: return "Balanced"
        case .fastest: return "Fast"
        }
    }
}

public struct HUDPillView: View {
    public static let width: CGFloat = 560
    public static let cornerRadius: CGFloat = 20

    @Bindable var state: HUDState
    let useMaterial: Bool
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(state: HUDState, useMaterial: Bool = true) {
        self.state = state
        self.useMaterial = useMaterial
    }

    private var shouldShowQuickSuggestions: Bool {
        state.showQuickSuggestions
            && state.phase == .idle
            && state.inputText.isEmpty
            && state.messages.isEmpty
            && !state.micActive
            && !state.quickSuggestions.isEmpty
    }

    private var hasInlineBanners: Bool {
        state.needsAccessibilityPermission
            || !state.partialTranscript.isEmpty
            || state.pausedBanner != nil
            || state.confirmation != nil
    }

    public var body: some View {
        FreefallSurface(
            cornerRadius: Self.cornerRadius,
            useMaterial: useMaterial,
            isFocused: inputFocused
        ) {
            VStack(alignment: .leading, spacing: 0) {
                commandBar
                    .padding(.horizontal, 16)
                    .frame(height: 52)

                if shouldShowQuickSuggestions {
                    quickSuggestionsRow
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                }

                if hasInlineBanners {
                    VStack(alignment: .leading, spacing: 8) {
                        if state.needsAccessibilityPermission {
                            permissionBannerRow
                        }
                        if !state.partialTranscript.isEmpty {
                            partialTranscriptRow
                        }
                        if let banner = state.pausedBanner {
                            pausedBanner(banner)
                        }
                        if let confirmation = state.confirmation {
                            ConfirmationBannerView(confirmation: confirmation) { state.confirm($0) }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }

                Rectangle()
                    .fill(FreefallTheme.Colors.divider)
                    .frame(height: 0.5)

                footer
                    .padding(.horizontal, 14)
                    .frame(height: 30)
            }
            .frame(width: Self.width)
        }
        .animation(FreefallTheme.Motion.transition(reduceMotion: reduceMotion), value: state.phase)
        .animation(FreefallTheme.Motion.transition(reduceMotion: reduceMotion), value: state.micActive)
        .onChange(of: state.focusToken) { inputFocused = true }
        .onChange(of: state.inputText) {
            if !state.inputText.isEmpty && state.isTranscriptLingering {
                state.partialTranscript = ""
                state.isTranscriptLingering = false
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.pill")
    }

    // MARK: - Row 1: Command Bar

    private var canSubmit: Bool {
        !state.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func shouldAllowTextFieldSubmit(phase: HUDPhase) -> Bool {
        phase != .acting
    }

    private var leadingSymbolName: String {
        if state.micActive && state.phase == .idle {
            return "waveform"
        }
        return state.phase.symbolName
    }

    private var leadingSymbolColor: Color {
        if state.micActive && state.phase == .idle {
            return FreefallTheme.Colors.accentSky
        }
        return state.phase.dotColor
    }

    private var commandBar: some View {
        HStack(spacing: 11) {
            Image(systemName: leadingSymbolName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(leadingSymbolColor)
                .frame(width: 18, height: 18, alignment: .center)
                .animation(FreefallTheme.Motion.transition(reduceMotion: reduceMotion), value: state.phase)
                .accessibilityLabel("Status: \(state.statusText)")
                .accessibilityIdentifier("hud.statusDot")

            TextField(
                "",
                text: $state.inputText,
                prompt: Text("Ask Freefall…").foregroundStyle(FreefallTheme.Colors.textMuted)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(FreefallTheme.Colors.textPrimary)
            .tint(FreefallTheme.Colors.accentSky)
            .focused($inputFocused)
            .onSubmit {
                guard Self.shouldAllowTextFieldSubmit(phase: state.phase) else { return }
                state.submit()
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Task")
            .accessibilityIdentifier("hud.input")

            if state.micActive {
                WaveformView(levels: state.audioLevels)
                    .accessibilityIdentifier("hud.waveform")
                    .transition(.opacity)
            }

            if canSubmit {
                submitButton
                    .transition(.opacity)
            }

            HStack(spacing: 6) {
                modeToggle
                micButton
                if state.isSessionActive {
                    stopButton
                        .transition(.opacity)
                }
            }
        }
    }

    private var submitButton: some View {
        Button { state.submit() } label: {
            Image(systemName: "return")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(FreefallTheme.Colors.accentSky)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(FreefallTheme.Colors.accentSky.opacity(0.14))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .help("Submit task (Return)")
        .accessibilityLabel("Submit")
        .accessibilityIdentifier("hud.submit")
    }

    private var modeToggle: some View {
        HStack(spacing: 0) {
            ForEach(AgentMode.allCases, id: \.self) { mode in
                let selected = state.mode == mode
                Button { state.setMode(mode) } label: {
                    Text(mode.label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(
                            selected ? FreefallTheme.Colors.textPrimary : FreefallTheme.Colors.textSecondary
                        )
                        .frame(width: 44, height: 22)
                        .background(
                            Capsule()
                                .fill(selected ? Color.white.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.label)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.white.opacity(0.06)))
        .animation(FreefallTheme.Motion.transition(reduceMotion: reduceMotion), value: state.mode)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mode")
        .accessibilityIdentifier("hud.mode")
    }

    /// Borderless mic icon; a clean flat recording dot appears only while recording.
    private var micButton: some View {
        FreefallGhostButton(
            isActive: state.micActive,
            tint: FreefallTheme.Colors.accentSky,
            cornerRadius: 14
        ) {
            state.toggleMic()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: state.micActive ? "mic.fill" : "mic")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 26, height: 26)
                if state.micActive {
                    Circle()
                        .fill(FreefallTheme.Colors.accentCoral)
                        .frame(width: 5, height: 5)
                        .offset(x: -4, y: 4)
                        .help("Privacy indicator: the microphone is recording")
                        .accessibilityLabel("Microphone recording")
                        .accessibilityIdentifier("hud.mic.indicator")
                }
            }
        }
        .help(state.micActive ? "Stop listening" : "Start listening")
        .accessibilityLabel(state.micActive ? "Stop listening" : "Start listening")
        .accessibilityIdentifier("hud.mic")
    }

    /// Clean stop button shown only while a session is active.
    private var stopButton: some View {
        Button { state.stop() } label: {
            ZStack {
                Circle()
                    .fill(FreefallTheme.Colors.accentCoral)
                    .frame(width: 22, height: 22)
                Image(systemName: "stop.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Stop the current task")
        .accessibilityLabel("Stop")
        .accessibilityIdentifier("hud.stop")
    }

    // MARK: - Row 2: Quiet Metadata Footer

    private var footer: some View {
        HStack(spacing: 8) {
            modelMenu
            speedMenu
            if state.hybridSplitActive {
                splitBadge
            }
            if state.hasUsageActivity {
                footerDot
                costLatency
            }

            Spacer(minLength: 12)

            Text(state.statusText)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(statusColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
                .accessibilityIdentifier("hud.status")

            HStack(spacing: 2) {
                commsButton
                settingsButton
            }
        }
    }

    private var statusColor: Color {
        switch state.phase {
        case .error: return FreefallTheme.Colors.accentCoral
        case .idle: return FreefallTheme.Colors.textMuted
        default: return FreefallTheme.Colors.textSecondary
        }
    }

    private var footerDot: some View {
        Text("·")
            .font(.system(size: 11.5, weight: .regular))
            .foregroundStyle(FreefallTheme.Colors.textMuted.opacity(0.55))
            .accessibilityHidden(true)
    }

    private func menuLabel(_ text: String) -> some View {
        HStack(spacing: 3) {
            Text(text)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 7.5, weight: .semibold))
                .opacity(0.65)
        }
        .font(.system(size: 11.5, weight: .regular))
        .foregroundStyle(FreefallTheme.Colors.textSecondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .fixedSize()
    }

    private var modelMenu: some View {
        Menu {
            ForEach(state.backendChoices) { choice in
                Button { state.selectBackend(id: choice.id) } label: {
                    if let note = choice.latencyNote {
                        Text("\(choice.name) · \(choice.costTier.badge) — \(note)")
                    } else {
                        Text("\(choice.name) · \(choice.costTier.badge)")
                    }
                }
            }
            if state.hybridSplitAvailable {
                Divider()
                Button { state.selectBackend(id: HUDState.hybridSplitID) } label: {
                    Text("\(HUDState.hybridSplitName) · System 2 planner + System 1 executor")
                }
            }
        } label: {
            menuLabel(state.activeBackendName)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose the model backend")
        .accessibilityLabel("Model")
        .accessibilityIdentifier("hud.model")
    }

    private var speedMenu: some View {
        Menu {
            ForEach(SpeedProfile.allCases, id: \.self) { profile in
                Button { state.setSpeedProfile(profile) } label: {
                    if profile == state.speedProfile {
                        Label(profile.label, systemImage: "checkmark")
                    } else {
                        Text(profile.label)
                    }
                }
            }
        } label: {
            menuLabel(state.speedProfile.label)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Speed profile: Careful, Balanced or Fast")
        .accessibilityLabel("Speed profile")
        .accessibilityIdentifier("hud.speed")
    }

    /// Subtle indigo `Split` badge shown only while hybrid mode is active.
    private var splitBadge: some View {
        Text("Split")
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(FreefallTheme.Colors.accentIndigo)
            .fixedSize()
            .help("Hybrid split active: System 2 planner + System 1 executor")
            .accessibilityLabel("Hybrid split active")
            .accessibilityIdentifier("hud.split")
    }

    private var costLatency: some View {
        HStack(spacing: 4) {
            Text(state.costText)
                .accessibilityIdentifier("hud.cost")
            Text("·")
                .foregroundStyle(FreefallTheme.Colors.textMuted.opacity(0.6))
                .accessibilityHidden(true)
            Text(state.latencyText)
                .accessibilityIdentifier("hud.latency")
        }
        .font(.system(size: 11, weight: .regular, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(FreefallTheme.Colors.textMuted)
        .lineLimit(1)
        .fixedSize()
        .help("In \(state.tokensIn) tokens · out \(state.tokensOut) tokens")
        .accessibilityElement(children: .contain)
    }

    /// Borderless transcript icon with a tiny sky dot for unread replies.
    private var commsButton: some View {
        FreefallGhostButton(isActive: state.isCommsVisible) {
            state.toggleComms()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: state.isCommsVisible ? "text.bubble.fill" : "text.bubble")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 24, height: 22)
                if state.hasUnreadComms {
                    Circle()
                        .fill(FreefallTheme.Colors.accentSky)
                        .frame(width: 5, height: 5)
                        .offset(x: -3, y: 3)
                }
            }
        }
        .help(state.isCommsVisible ? "Hide transcript" : "Show transcript")
        .accessibilityLabel(state.isCommsVisible ? "Hide transcript" : "Show transcript")
        .accessibilityIdentifier("hud.comms")
    }

    private var settingsButton: some View {
        FreefallGhostButton {
            state.openSettings()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 22)
        }
        .help("Open settings")
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("hud.settings")
    }

    // MARK: - Quick-Start Chips & Inline Banners

    private var quickSuggestionsRow: some View {
        HStack(spacing: 6) {
            ForEach(Array(state.quickSuggestions.prefix(3).enumerated()), id: \.offset) { index, suggestion in
                FreefallGhostButton(cornerRadius: 12) {
                    state.applySuggestion(suggestion)
                } label: {
                    Text(suggestion)
                        .font(.system(size: 11.5, weight: .regular))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.055))
                        )
                }
                .accessibilityLabel(suggestion)
                .accessibilityIdentifier("hud.suggestion.\(index)")
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.suggestions")
    }

    private var permissionBannerRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.tap")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(FreefallTheme.Colors.accentAmber.opacity(0.9))
                .accessibilityHidden(true)

            Text("Turn on Accessibility so Freefall can click for you")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(FreefallTheme.Colors.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("hud.permissionBanner.text")

            Spacer(minLength: 8)

            FreefallGhostButton(isActive: true, tint: FreefallTheme.Colors.accentSky, cornerRadius: 7) {
                state.openPermissions()
            } label: {
                Text("Open Settings")
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
            }
            .accessibilityLabel("Open Accessibility Settings")
            .accessibilityIdentifier("hud.permissionBanner.open")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.permissionBanner")
    }

    private var partialTranscriptRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            TranscriptListeningIndicator(isActive: state.micActive && !state.isTranscriptLingering)
            Text(state.partialTranscript)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(
                    state.isTranscriptLingering
                        ? FreefallTheme.Colors.textSecondary
                        : FreefallTheme.Colors.textPrimary
                )
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("hud.transcript")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
    }

    private func pausedBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(FreefallTheme.Colors.accentAmber)
            Text(text)
                .font(FreefallTheme.Typography.bodySemibold)
                .foregroundStyle(FreefallTheme.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("hud.pausedBanner")
            Spacer(minLength: 8)

            FreefallGhostButton {
                state.stop()
            } label: {
                Text("Stop")
                    .font(FreefallTheme.Typography.control)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
            .accessibilityIdentifier("hud.paused.stop")

            FreefallGhostButton(isActive: true, tint: FreefallTheme.Colors.accentAmber) {
                state.resume()
            } label: {
                Text("Resume")
                    .font(FreefallTheme.Typography.controlSemibold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
            .accessibilityIdentifier("hud.resume")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FreefallTheme.Colors.accentAmber.opacity(0.09))
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.paused")
    }
}

/// Subtle animated listening indicator shown next to live voice transcription.
private struct TranscriptListeningIndicator: View {
    let isActive: Bool
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isActive ? FreefallTheme.Colors.accentSky : FreefallTheme.Colors.textMuted)
            .opacity(isActive && !reduceMotion ? (pulse ? 1.0 : 0.45) : 0.85)
            .onAppear {
                guard isActive, !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .onChange(of: isActive) { _, active in
                if active, !reduceMotion {
                    withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                        pulse = true
                    }
                } else {
                    pulse = false
                }
            }
            .accessibilityHidden(true)
    }
}

/// Live mic level bars.
struct WaveformView: View {
    let levels: [Float]
    private let barCount = 12

    var body: some View {
        let shown = Array(levels.suffix(barCount))
        let padded = Array(repeating: Float(0), count: max(0, barCount - shown.count)) + shown
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(padded.enumerated()), id: \.offset) { _, level in
                let clamped = CGFloat(min(max(level, 0), 1))
                Capsule()
                    .fill(FreefallTheme.Colors.accentSky.opacity(0.55 + 0.45 * Double(clamped)))
                    .frame(width: 2, height: 3 + clamped * 13)
            }
        }
        .frame(height: 16)
        .accessibilityLabel("Microphone level")
    }
}

public struct ConfirmationBannerView: View {
    let confirmation: HUDConfirmation
    let decide: (Bool) -> Void

    public init(confirmation: HUDConfirmation, decide: @escaping (Bool) -> Void) {
        self.confirmation = confirmation
        self.decide = decide
    }

    private var riskColor: Color {
        confirmation.risk == .high
            ? FreefallTheme.Colors.accentCoral
            : FreefallTheme.Colors.accentAmber
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: confirmation.risk == .high ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(riskColor)
                    .accessibilityHidden(true)

                Text(confirmation.summary)
                    .font(FreefallTheme.Typography.bodySemibold)
                    .foregroundStyle(FreefallTheme.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("hud.confirm.summary")

                Text(confirmation.risk == .high ? "High risk" : "Medium risk")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(riskColor)
                    .fixedSize()
                    .accessibilityIdentifier("hud.confirm.risk")
            }

            if !confirmation.details.isEmpty {
                Text(confirmation.details)
                    .font(FreefallTheme.Typography.control)
                    .foregroundStyle(FreefallTheme.Colors.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
                    .accessibilityIdentifier("hud.confirm.details")
            }

            if let seconds = confirmation.countdown {
                countdownBar(seconds: seconds)
                    .padding(.leading, 20)
            }

            HStack(spacing: 6) {
                Spacer()
                FreefallGhostButton {
                    decide(false)
                } label: {
                    Text("Cancel")
                        .font(FreefallTheme.Typography.control)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("hud.confirm.cancel")

                Button {
                    decide(true)
                } label: {
                    Text(confirmLabel)
                        .font(FreefallTheme.Typography.controlSemibold)
                        .monospacedDigit()
                        .foregroundStyle(FreefallTheme.Colors.surfaceHUD)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(riskColor)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("hud.confirm.confirm")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(riskColor.opacity(0.09))
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.confirm")
    }

    private func countdownBar(seconds: Int) -> some View {
        let fraction = min(max(CGFloat(seconds) / 3.0, 0), 1)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.08))
                Capsule()
                    .fill(riskColor.opacity(0.8))
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }

    private var confirmLabel: String {
        if let seconds = confirmation.countdown { return "Confirm (\(seconds)s)" }
        return "Confirm"
    }
}
