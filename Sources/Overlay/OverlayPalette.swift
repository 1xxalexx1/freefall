import SwiftUI
import FreefallCore

/// Parsed RGBA value used for hex accent colors and contrast decisions.
struct OverlayRGBA: Sendable, Equatable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    /// Parses CSS-style hex strings: "#RGB", "#RRGGBB", or "#RRGGBBAA"
    /// (leading "#" optional). Returns nil for anything else.
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard [3, 6, 8].contains(s.count), s.allSatisfy(\.isHexDigit) else { return nil }
        let digits = s.map { Double($0.hexDigitValue ?? 0) }
        func pair(_ i: Int) -> Double { (digits[i] * 16 + digits[i + 1]) / 255 }
        switch digits.count {
        case 3:
            r = digits[0] / 15; g = digits[1] / 15; b = digits[2] / 15; a = 1
        case 6:
            r = pair(0); g = pair(2); b = pair(4); a = 1
        case 8:
            r = pair(0); g = pair(2); b = pair(4); a = pair(6)
        default:
            return nil
        }
    }

    var luminance: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    var color: Color { Color(red: r, green: g, blue: b, opacity: a) }
}

/// High-contrast palette rules for annotation shapes.
public enum OverlayPalette {
    public static let defaultAccentHex = "#FFB300"
    static let defaultAccent = OverlayRGBA(hex: defaultAccentHex)!.color

    /// Item color parsed from the item's hex string, or the default amber accent.
    public static func accent(for item: OverlayItem) -> Color {
        item.color.flatMap { OverlayRGBA(hex: $0)?.color } ?? defaultAccent
    }

    /// Black or white, whichever reads on top of the item's accent color.
    public static func readableText(for item: OverlayItem) -> Color {
        let bg = item.color.flatMap { OverlayRGBA(hex: $0) } ?? OverlayRGBA(hex: defaultAccentHex)!
        return bg.luminance > 0.6 ? Color.black : Color.white
    }
}
