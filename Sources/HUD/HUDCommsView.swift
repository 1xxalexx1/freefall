import AppKit
import SwiftUI

/// Separate floating transcript panel so full assistant replies and step chips are never truncated.
public struct HUDCommsView: View {
    public static let width: CGFloat = 540
    public static let minHeight: CGFloat = 92
    public static let maxHeight: CGFloat = 420
    private static let headerHeight: CGFloat = 34
    private static let bottomAnchorID = "comms.bottomAnchor"

    @Bindable var state: HUDState
    let useMaterial: Bool
    let onClose: (() -> Void)?
    let onCopy: ((String) -> Void)?

    @State private var measuredBodyHeight: CGFloat?
    @State private var copiedFeedback = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        state: HUDState,
        useMaterial: Bool = true,
        onClose: (() -> Void)? = nil,
        onCopy: ((String) -> Void)? = nil
    ) {
        self.state = state
        self.useMaterial = useMaterial
        self.onClose = onClose
        self.onCopy = onCopy
    }

    private var minBodyHeight: CGFloat { Self.minHeight - Self.headerHeight }
    private var maxBodyHeight: CGFloat { Self.maxHeight - Self.headerHeight }

    private var turnCount: Int {
        let userTurns = state.messages.filter { $0.role == .user }.count
        return userTurns > 0 ? userTurns : state.messages.count
    }

    private var turnLabel: String {
        if state.messages.isEmpty { return "Empty" }
        let count = turnCount
        return count == 1 ? "1 turn" : "\(count) turns"
    }

    private var lastCopyableText: String? {
        if let assistant = state.lastAssistantMessage, !assistant.text.isEmpty {
            return assistant.text
        }
        return state.messages.last(where: { !$0.text.isEmpty })?.text
    }

    /// Fallback height estimate for the initial synchronous layout pass before geometry is measured.
    private var estimatedBodyHeight: CGFloat {
        guard !state.messages.isEmpty else { return minBodyHeight }
        var total: CGFloat = 24
        for message in state.messages {
            let charsPerLine: CGFloat = message.role == .user ? 64 : 68
            let explicitNewlines = CGFloat(message.text.components(separatedBy: "\n").count - 1)
            let wrappedLines = max(1, ceil(CGFloat(message.text.count) / charsPerLine)) + explicitNewlines
            let lineHeight: CGFloat = message.role == .user ? 18 : 22
            total += wrappedLines * lineHeight + 16
            if !message.steps.isEmpty {
                let tagRows = max(1, ceil(CGFloat(message.steps.count) / 4.0))
                total += tagRows * 16 + 6
            }
        }
        return min(max(total, minBodyHeight), maxBodyHeight)
    }

    private var resolvedBodyHeight: CGFloat {
        let raw = measuredBodyHeight ?? estimatedBodyHeight
        return min(max(raw, minBodyHeight), maxBodyHeight)
    }

    public var body: some View {
        FreefallSurface(cornerRadius: 16, useMaterial: useMaterial) {
            VStack(spacing: 0) {
                headerBar
                Rectangle()
                    .fill(FreefallTheme.Colors.divider)
                    .frame(height: 1)
                transcriptBody
            }
            .frame(width: Self.width)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comms.panel")
    }

    private var headerBar: some View {
        ZStack(alignment: .top) {
            Capsule()
                .fill(Color.white.opacity(0.18))
                .frame(width: 30, height: 3)
                .padding(.top, 5)
                .accessibilityHidden(true)

            HStack(spacing: 6) {
                Text("Transcript")
                    .font(FreefallTheme.Typography.controlSemibold)
                    .foregroundStyle(FreefallTheme.Colors.textPrimary)

                Text(turnLabel)
                    .font(FreefallTheme.Typography.micro)
                    .monospacedDigit()
                    .foregroundStyle(FreefallTheme.Colors.textMuted)

                Spacer(minLength: 8)

                FreefallGhostButton(
                    isActive: copiedFeedback,
                    isDisabled: lastCopyableText == nil,
                    tint: FreefallTheme.Colors.accentEmerald
                ) {
                    copyLastMessage()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                        Text(copiedFeedback ? "Copied" : "Copy")
                            .font(FreefallTheme.Typography.micro)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                }
                .help("Copy the latest reply")
                .accessibilityLabel("Copy last reply")
                .accessibilityIdentifier("comms.copy")

                FreefallGhostButton(isDisabled: state.messages.isEmpty) {
                    state.clearComms()
                } label: {
                    Text("Clear")
                        .font(FreefallTheme.Typography.micro)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                }
                .help("Clear transcript")
                .accessibilityLabel("Clear transcript")
                .accessibilityIdentifier("comms.clear")

                FreefallGhostButton {
                    if let onClose {
                        onClose()
                    } else {
                        state.toggleComms()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .help("Close transcript")
                .accessibilityLabel("Close transcript")
                .accessibilityIdentifier("comms.close")
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .frame(height: Self.headerHeight)
        }
        .frame(height: Self.headerHeight)
    }

    private var transcriptBody: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    if state.messages.isEmpty {
                        emptyState
                    } else {
                        ForEach(Array(state.messages.enumerated()), id: \.element.id) { index, message in
                            messageRow(message)
                                .padding(.top, index > 0 && message.role == .user ? 8 : 0)
                        }
                    }
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchorID)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    if newHeight > 0 {
                        measuredBodyHeight = newHeight
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .frame(height: resolvedBodyHeight)
            .accessibilityIdentifier("comms.scroll")
            .onChange(of: state.messages.count) {
                scrollToBottom(proxy: proxy)
            }
            .onChange(of: state.messages.last?.text) {
                scrollToBottom(proxy: proxy)
            }
            .onChange(of: state.messages.last?.steps.count) {
                scrollToBottom(proxy: proxy)
            }
        }
    }

    private var emptyState: some View {
        Text("Ask Freefall above. Full replies and step logs appear here.")
            .font(FreefallTheme.Typography.body)
            .foregroundStyle(FreefallTheme.Colors.textMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 2)
    }

    @ViewBuilder
    private func messageRow(_ message: HUDMessage) -> some View {
        Group {
            switch message.role {
            case .user:
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("You")
                        .font(FreefallTheme.Typography.microSemibold)
                        .foregroundStyle(FreefallTheme.Colors.textMuted)
                        .frame(width: 26, alignment: .leading)
                    Text(message.text)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(FreefallTheme.Colors.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .assistant:
                VStack(alignment: .leading, spacing: 6) {
                    Text(message.text)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(FreefallTheme.Colors.textPrimary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !message.steps.isEmpty || message.isStreaming {
                        FreefallFlowLayout(spacing: 10, lineSpacing: 3) {
                            ForEach(Array(message.steps.enumerated()), id: \.offset) { _, step in
                                stepTag(step)
                            }
                            if message.isStreaming {
                                StreamingCursorView()
                            }
                        }
                    }
                }
            case .system:
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(message.text)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(FreefallTheme.Colors.accentCoral)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comms.message.\(message.id.uuidString)")
    }

    /// Quiet borderless step tag, e.g. `· Focused Zen`.
    private func stepTag(_ step: String) -> some View {
        Text("· \(step)")
            .font(FreefallTheme.Typography.micro)
            .foregroundStyle(FreefallTheme.Colors.textMuted)
            .lineLimit(1)
            .textSelection(.enabled)
    }

    private func scrollToBottom(proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        } else {
            withAnimation(.easeOut(duration: FreefallTheme.Motion.fastDuration)) {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private func copyLastMessage() {
        guard let text = lastCopyableText else { return }
        if let onCopy {
            onCopy(text)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.4))
            copiedFeedback = false
        }
    }
}

/// Subtle live streaming pulse shown at the tail of an in-flight assistant reply.
private struct StreamingCursorView: View {
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(FreefallTheme.Colors.accentSky)
                .frame(width: 5, height: 5)
                .opacity(reduceMotion ? 0.85 : (pulse ? 0.95 : 0.3))
            Text("Streaming")
                .font(FreefallTheme.Typography.micro)
                .foregroundStyle(FreefallTheme.Colors.textMuted)
        }
        .accessibilityLabel("Streaming reply")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}
