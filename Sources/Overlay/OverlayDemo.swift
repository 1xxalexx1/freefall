import Foundation
import FreefallCore

/// Static sample set for `--demo-overlay` and tests, laid out for a
/// 1440x900 screen at CG origin (0,0).
public enum OverlayDemo {
    public static let screenFrame = Rect(x: 0, y: 0, width: 1440, height: 900)

    public static let items: [OverlayItem] = [
        OverlayItem(
            id: "demo-spotlight",
            kind: .spotlight,
            rect: Rect(x: 320, y: 240, width: 560, height: 340),
            color: "#FFB300"
        ),
        OverlayItem(
            id: "demo-box",
            kind: .box,
            rect: Rect(x: 360, y: 300, width: 220, height: 110),
            color: "#FF3B30"
        ),
        OverlayItem(
            id: "demo-label",
            kind: .label,
            points: [Point(x: 470, y: 270)],
            text: "Compose new message",
            color: "#FF3B30"
        ),
        OverlayItem(
            id: "demo-arrow",
            kind: .arrow,
            points: [Point(x: 620, y: 540), Point(x: 490, y: 416)],
            color: "#00E5FF"
        ),
        OverlayItem(
            id: "demo-halo",
            kind: .cursorHalo,
            points: [Point(x: 470, y: 355)],
            color: "#00E5FF"
        ),
        OverlayItem(
            id: "demo-caption",
            kind: .stepCaption,
            text: "Click Compose to start a new message",
            color: "#FFB300"
        ),
    ]
}
