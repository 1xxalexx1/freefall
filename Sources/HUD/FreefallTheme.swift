import SwiftUI

/// Centralized design tokens and reusable product-register UI primitives for Freefall HUD.
public enum FreefallTheme {
    // MARK: - Colors

    public enum Colors {
        /// Base neutral dark charcoal surface (#161618 — Apple dark vibrancy aligned).
        public static let surfaceBase = Color(red: 0x16 / 255.0, green: 0x16 / 255.0, blue: 0x18 / 255.0)
        /// Secondary neutral surface for sidebars and headers (#1C1C1E).
        public static let surfaceSubtle = Color(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0)
        /// Elevated surface / recessed input well (#242426).
        public static let surfaceElevated = Color(red: 0x24 / 255.0, green: 0x24 / 255.0, blue: 0x26 / 255.0)
        /// Hover / subtle control fill (#2C2C2E).
        public static let surfaceHover = Color(red: 0x2C / 255.0, green: 0x2C / 255.0, blue: 0x2E / 255.0)
        /// Pressed / active control fill (#3A3A3C).
        public static let surfaceActive = Color(red: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x3C / 255.0)

        /// Snapshot / non-vibrant HUD surface (#1C1C1E — Control Center / Spotlight dark vibrancy).
        public static let surfaceHUD = Color(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0)
        /// Quiet in-panel divider (white @ 8%).
        public static let divider = Color.white.opacity(0.08)
        /// Ghost-button hover fill (white @ 8%).
        public static let ghostHover = Color.white.opacity(0.08)
        /// Ghost-button pressed / selected fill (white @ 13%).
        public static let ghostActive = Color.white.opacity(0.13)

        /// Ultra-subtle native hairline stroke (white @ 11%).
        public static let hairline = Color.white.opacity(0.11)
        /// Slightly stronger hairline for elevated controls (white @ 16%).
        public static let hairlineStrong = Color.white.opacity(0.16)

        /// Primary high-contrast text (#F5F5F7).
        public static let textPrimary = Color(red: 0xF5 / 255.0, green: 0xF5 / 255.0, blue: 0xF7 / 255.0)
        /// Secondary text (#AEAEB2 — Apple systemGray2 dark).
        public static let textSecondary = Color(red: 0xAE / 255.0, green: 0xAE / 255.0, blue: 0xB2 / 255.0)
        /// Muted / placeholder text (#8E8E93 — Apple systemGray, >= 4.5:1 on #1C1C1E).
        public static let textMuted = Color(red: 0x8E / 255.0, green: 0x8E / 255.0, blue: 0x93 / 255.0)

        /// Focus / Active selection / Listening: Apple systemBlue dark (#0A84FF).
        public static let accentSky = Color(red: 0x0A / 255.0, green: 0x84 / 255.0, blue: 0xFF / 255.0)
        /// Focused hairline ring (accentSky @ 50%).
        public static let focusRing = accentSky.opacity(0.50)
        /// Acting / Success: Apple systemGreen dark (#30D158).
        public static let accentEmerald = Color(red: 0x30 / 255.0, green: 0xD1 / 255.0, blue: 0x58 / 255.0)
        /// Pause / Confirm Medium: Apple systemOrange dark (#FF9F0A).
        public static let accentAmber = Color(red: 0xFF / 255.0, green: 0x9F / 255.0, blue: 0x0A / 255.0)
        /// Stop / High Risk / Error: Apple systemRed dark (#FF453A).
        public static let accentCoral = Color(red: 0xFF / 255.0, green: 0x45 / 255.0, blue: 0x3A / 255.0)
        /// Hybrid S2/S1 badge / Thinking: Apple systemIndigo dark (#5E5CE6).
        public static let accentIndigo = Color(red: 0x5E / 255.0, green: 0x5C / 255.0, blue: 0xE6 / 255.0)
    }

    // MARK: - Spacing

    public enum Spacing {
        public static let xxs: CGFloat = 4
        public static let xs: CGFloat = 6
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 20
    }

    // MARK: - Radius

    public enum Radius {
        public static let sm: CGFloat = 6
        public static let md: CGFloat = 10
        public static let lg: CGFloat = 14
        public static let panel: CGFloat = 20
    }

    // MARK: - Typography

    public enum Typography {
        public static let micro: Font = .system(size: 11, weight: .medium)
        public static let microSemibold: Font = .system(size: 11, weight: .semibold)
        public static let microMono: Font = .system(size: 11, weight: .medium, design: .monospaced)
        public static let control: Font = .system(size: 12, weight: .medium)
        public static let controlSemibold: Font = .system(size: 12, weight: .semibold)
        public static let body: Font = .system(size: 13, weight: .regular)
        public static let bodySemibold: Font = .system(size: 13, weight: .semibold)
        public static let input: Font = .system(size: 14, weight: .regular)
        public static let heading: Font = .system(size: 16, weight: .semibold)
    }

    // MARK: - Motion

    public enum Motion {
        public static let fastDuration: Double = 0.16
        public static let standardDuration: Double = 0.18

        public static func transition(reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .easeOut(duration: standardDuration)
        }
    }
}

// MARK: - Reusable Components

/// Floating HUD surface.
///
/// With `useMaterial == true` the surface is transparent: the hosting panel wraps the SwiftUI
/// content in a real `NSVisualEffectView` (`.hudWindow`, behind-window blur, rounded + masked),
/// so painting another fill here would only muddy the native vibrancy.
/// With `useMaterial == false` (offscreen PNG snapshots) it paints a solid `#14161B` surface with
/// a 0.5pt hairline and soft drop shadow that approximates the live panel.
public struct FreefallSurface<Content: View>: View {
    let cornerRadius: CGFloat
    let useMaterial: Bool
    let isFocused: Bool
    let content: Content

    public init(
        cornerRadius: CGFloat = FreefallTheme.Radius.panel,
        useMaterial: Bool = true,
        isFocused: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.useMaterial = useMaterial
        self.isFocused = isFocused
        self.content = content()
    }

    public var body: some View {
        Group {
            if useMaterial {
                content
                    .background(Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .inset(by: 0.5)
                            .stroke(FreefallTheme.Colors.hairline, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    )
            } else {
                content
                    .background(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(FreefallTheme.Colors.surfaceHUD)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .inset(by: 0.5)
                            .stroke(FreefallTheme.Colors.hairline, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .shadow(color: Color.black.opacity(0.42), radius: 24, x: 0, y: 12)
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

/// Borderless ghost button: no outline, only a soft rounded fill on hover or when selected.
public struct FreefallGhostButton<Label: View>: View {
    let isActive: Bool
    let isDisabled: Bool
    let tint: Color?
    let cornerRadius: CGFloat
    let action: () -> Void
    let label: Label

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        isActive: Bool = false,
        isDisabled: Bool = false,
        tint: Color? = nil,
        cornerRadius: CGFloat = 6,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) {
        self.isActive = isActive
        self.isDisabled = isDisabled
        self.tint = tint
        self.cornerRadius = cornerRadius
        self.action = action
        self.label = label()
    }

    private var foreground: Color {
        if isDisabled { return FreefallTheme.Colors.textMuted.opacity(0.55) }
        if let tint, isActive { return tint }
        return isActive || isHovered ? FreefallTheme.Colors.textPrimary : FreefallTheme.Colors.textSecondary
    }

    private var fill: Color {
        if isDisabled { return .clear }
        if isActive { return tint.map { $0.opacity(0.16) } ?? FreefallTheme.Colors.ghostActive }
        return isHovered ? FreefallTheme.Colors.ghostHover : .clear
    }

    public var body: some View {
        Button(action: action) {
            label
                .foregroundStyle(foreground)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill)
                )
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: FreefallTheme.Motion.fastDuration)) {
                    isHovered = hovering
                }
            }
        }
    }
}

/// Fill-only pill button (no outline) with hover and active states.
public struct FreefallPillButton<Label: View>: View {
    public enum Tone: Sendable, Equatable {
        case neutral
        case accent(Color)
        case destructive
    }

    let tone: Tone
    let isActive: Bool
    let isDisabled: Bool
    let action: () -> Void
    let label: Label

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        tone: Tone = .neutral,
        isActive: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) {
        self.tone = tone
        self.isActive = isActive
        self.isDisabled = isDisabled
        self.action = action
        self.label = label()
    }

    private var fillColor: Color {
        if isDisabled { return FreefallTheme.Colors.ghostHover.opacity(0.5) }
        switch tone {
        case .neutral:
            if isActive { return FreefallTheme.Colors.ghostActive }
            return isHovered ? FreefallTheme.Colors.ghostActive : FreefallTheme.Colors.ghostHover
        case .accent(let color):
            if isActive { return color.opacity(0.18) }
            return isHovered ? color.opacity(0.14) : FreefallTheme.Colors.ghostHover
        case .destructive:
            return isHovered ? FreefallTheme.Colors.accentCoral.opacity(0.95) : FreefallTheme.Colors.accentCoral.opacity(0.82)
        }
    }

    private var foregroundColor: Color {
        if isDisabled { return FreefallTheme.Colors.textMuted.opacity(0.78) }
        switch tone {
        case .neutral:
            return isActive || isHovered ? FreefallTheme.Colors.textPrimary : FreefallTheme.Colors.textSecondary
        case .accent(let color):
            return isActive ? color : (isHovered ? FreefallTheme.Colors.textPrimary : FreefallTheme.Colors.textSecondary)
        case .destructive:
            return FreefallTheme.Colors.surfaceBase
        }
    }

    public var body: some View {
        Button(action: action) {
            label
                .foregroundStyle(foregroundColor)
                .background(Capsule().fill(fillColor))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: FreefallTheme.Motion.fastDuration)) {
                    isHovered = hovering
                }
            }
        }
    }
}

/// Restrained section label for Settings, Onboarding, and Comms headers.
public struct FreefallSectionLabel: View {
    let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Text(text)
            .font(FreefallTheme.Typography.controlSemibold)
            .foregroundStyle(FreefallTheme.Colors.textSecondary)
    }
}

/// Calm, flat semantic status indicator (no neon glow).
public struct FreefallStatusDot: View {
    let color: Color
    let isActive: Bool
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(color: Color, isActive: Bool = false, size: CGFloat = 7) {
        self.color = color
        self.isActive = isActive
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .animation(FreefallTheme.Motion.transition(reduceMotion: reduceMotion), value: color)
    }
}

/// Wrapping horizontal flow layout for compact inline step chips.
struct FreefallFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + lineSpacing
                lineHeight = 0
            }
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
            totalWidth = max(totalWidth, currentX - spacing)
        }
        return CGSize(width: min(totalWidth, maxWidth), height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + lineSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
        }
    }
}
