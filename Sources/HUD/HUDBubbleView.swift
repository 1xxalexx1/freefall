import AppKit
import SwiftUI

/// Pure AppKit text measurement helper for floating speech bubbles so the hosting `NSPanel`
/// can be sized generously BEFORE layout instead of collapsing wrapped SwiftUI text.
public enum HUDBubbleLayout {
    public static let minWidth: CGFloat = 240
    public static let maxWidth: CGFloat = 460
    public static let minHeight: CGFloat = 52
    public static let maxHeight: CGFloat = 260

    public static let fontSize: CGFloat = 13.5
    public static let lineSpacing: CGFloat = 3
    /// Horizontal padding budget on each side used for frame sizing (leaves comfortable breathing room).
    public static let horizontalPadding: CGFloat = 18
    /// Vertical padding budget on top and bottom used for frame sizing.
    public static let verticalPadding: CGFloat = 13
    /// Extra vertical safety buffer so SwiftUI wrapped text never truncates.
    public static let verticalSafetyPadding: CGFloat = 20
    /// Leading status icon (14pt) + HStack spacing (10pt).
    public static let leadingDotRoom: CGFloat = 24
    /// Trailing HStack spacing (10pt) + close button (18pt).
    public static let trailingCloseRoom: CGFloat = 28

    public struct Measurement: Sendable, Equatable {
        public var size: CGSize
        public var requiresScroll: Bool

        public init(size: CGSize, requiresScroll: Bool) {
            self.size = size
            self.requiresScroll = requiresScroll
        }
    }

    public static func measure(
        text: String,
        minWidth: CGFloat = HUDBubbleLayout.minWidth,
        maxWidth: CGFloat = HUDBubbleLayout.maxWidth,
        maxHeight: CGFloat = HUDBubbleLayout.maxHeight
    ) -> Measurement {
        let clampedMinWidth = max(1, minWidth)
        let clampedMaxWidth = max(clampedMinWidth, maxWidth)
        let clampedMinHeight = min(HUDBubbleLayout.minHeight, maxHeight)
        let clampedMaxHeight = max(clampedMinHeight, maxHeight)

        let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)

        let chromeWidth = horizontalPadding * 2 + leadingDotRoom + trailingCloseRoom
        let unconstrained = attributed.boundingRect(
            with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let desiredWidth = ceil(unconstrained.width) + chromeWidth
        let width = min(max(desiredWidth, clampedMinWidth), clampedMaxWidth).rounded(.up)

        let textWidth = max(1, width - chromeWidth - 8)
        let wrapped = attributed.boundingRect(
            with: NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let isSingleLine = wrapped.height <= fontSize * 1.65
        let safety: CGFloat = isSingleLine ? 8 : verticalSafetyPadding
        let naturalHeight = ceil(wrapped.height) + verticalPadding * 2 + safety
        let requiresScroll = naturalHeight > clampedMaxHeight
        let height = min(max(naturalHeight, clampedMinHeight), clampedMaxHeight).rounded(.up)

        return Measurement(size: CGSize(width: width, height: height), requiresScroll: requiresScroll)
    }
}

/// Adaptive, generously padded Skydive-style floating speech bubble anchored below the HUD pill.
public struct HUDBubbleView: View {
    public static let minWidth: CGFloat = HUDBubbleLayout.minWidth
    public static let maxWidth: CGFloat = HUDBubbleLayout.maxWidth
    public static let minHeight: CGFloat = HUDBubbleLayout.minHeight
    public static let maxHeight: CGFloat = HUDBubbleLayout.maxHeight
    public static let cornerRadius: CGFloat = 14

    let bubble: HUDBubble
    let useMaterial: Bool
    let onDismiss: (() -> Void)?
    let onHoverChange: ((Bool) -> Void)?

    @State private var isHovered = false
    @State private var isCloseHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        bubble: HUDBubble,
        useMaterial: Bool = true,
        onDismiss: (() -> Void)? = nil,
        onHoverChange: ((Bool) -> Void)? = nil
    ) {
        self.bubble = bubble
        self.useMaterial = useMaterial
        self.onDismiss = onDismiss
        self.onHoverChange = onHoverChange
    }

    private var iconName: String {
        switch bubble.style {
        case .success: return "checkmark.circle"
        case .info: return "info.circle"
        case .error: return "exclamationmark.triangle"
        }
    }

    private var iconColor: Color {
        switch bubble.style {
        case .success: return FreefallTheme.Colors.accentEmerald.opacity(0.85)
        case .info: return FreefallTheme.Colors.textSecondary
        case .error: return FreefallTheme.Colors.accentCoral.opacity(0.9)
        }
    }

    public var body: some View {
        let layout = HUDBubbleLayout.measure(text: bubble.text)

        FreefallSurface(cornerRadius: Self.cornerRadius, useMaterial: useMaterial) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 14, height: 18, alignment: .center)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                Group {
                    if layout.requiresScroll {
                        ScrollView(.vertical, showsIndicators: true) {
                            bubbleText
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        bubbleText
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                closeButton
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(
                width: layout.size.width,
                height: layout.requiresScroll ? layout.size.height : nil,
                alignment: .leading
            )
            .frame(minHeight: layout.size.height, alignment: .leading)
        }
        .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .onTapGesture {
            onDismiss?()
        }
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: FreefallTheme.Motion.fastDuration)) {
                    isHovered = hovering
                }
            }
            onHoverChange?(hovering)
        }
        .help("Hover to keep reading · Click to dismiss")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(bubble.text)
        .accessibilityHint("Click to dismiss")
        .accessibilityIdentifier("hud.bubble")
    }

    private var bubbleText: some View {
        Text(bubble.text)
            .font(.system(size: HUDBubbleLayout.fontSize, weight: .regular))
            .foregroundStyle(Color.white)
            .lineSpacing(HUDBubbleLayout.lineSpacing)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("hud.bubble.text")
    }

    private var closeButton: some View {
        Button {
            onDismiss?()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(
                    isCloseHovered
                        ? FreefallTheme.Colors.textPrimary
                        : (isHovered ? FreefallTheme.Colors.textSecondary : FreefallTheme.Colors.textMuted.opacity(0.45))
                )
                .frame(width: 18, height: 18)
                .background(
                    Circle()
                        .fill(
                            isCloseHovered
                                ? FreefallTheme.Colors.ghostActive
                                : (isHovered ? FreefallTheme.Colors.ghostHover : Color.clear)
                        )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if reduceMotion {
                isCloseHovered = hovering
            } else {
                withAnimation(.easeOut(duration: FreefallTheme.Motion.fastDuration)) {
                    isCloseHovered = hovering
                }
            }
        }
        .help("Dismiss")
        .accessibilityLabel("Dismiss")
        .accessibilityIdentifier("hud.bubble.close")
    }
}
