import SwiftUI
import FreefallCore

/// Draws annotation items in AX/CG global top-left coordinates, positioned
/// relative to `screenFrame` (the CG frame of the screen this view covers).
public struct OverlayView: View {
    public let items: [OverlayItem]
    public let screenFrame: Rect

    public init(items: [OverlayItem], screenFrame: Rect) {
        self.items = items
        self.screenFrame = screenFrame
    }

    private struct Entry: Identifiable {
        let key: String
        let item: OverlayItem
        let index: Int
        let captionNumber: Int

        var id: String { key }
    }

    public var body: some View {
        ZStack {
            ForEach(orderedEntries) { entry in
                itemShape(entry)
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height, alignment: .topLeading)
        .accessibilityIdentifier("overlay.canvas")
    }

    /// Spotlight dim layers first so they never cover other shapes.
    private var orderedEntries: [Entry] {
        var entries: [Entry] = []
        entries.reserveCapacity(items.count)
        var captions = 0
        for (index, item) in items.enumerated() {
            let isCaption = item.kind == .stepCaption
            if isCaption { captions += 1 }
            entries.append(Entry(
                key: item.id ?? "item-\(index)",
                item: item,
                index: index,
                captionNumber: isCaption ? captions : 0
            ))
        }
        return entries.sorted { a, b in
            let aPriority = a.item.kind == .spotlight ? 0 : 1
            let bPriority = b.item.kind == .spotlight ? 0 : 1
            if aPriority != bPriority { return aPriority < bPriority }
            return a.index < b.index
        }
    }

    @ViewBuilder
    private func itemShape(_ entry: Entry) -> some View {
        Group {
            switch entry.item.kind {
            case .box: boxShape(entry)
            case .arrow: arrowShape(entry)
            case .label: labelShape(entry)
            case .spotlight: spotlightShape(entry)
            case .cursorHalo: haloShape(entry)
            case .stepCaption: captionShape(entry)
            }
        }
        .accessibilityIdentifier("overlay.item.\(entry.key)")
    }

    // MARK: - Kind shapes

    private func boxShape(_ entry: Entry) -> some View {
        Group {
            if let rect = entry.item.rect {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(OverlayPalette.accent(for: entry.item), lineWidth: 3)
                    .frame(width: rect.width, height: rect.height)
                    .position(localCenter(of: rect))
            }
        }
    }

    private func arrowShape(_ entry: Entry) -> some View {
        Group {
            if let points = entry.item.points, points.count >= 2 {
                let accent = OverlayPalette.accent(for: entry.item)
                let from = localPoint(points[0])
                let to = localPoint(points[1])
                ZStack {
                    Path { path in
                        path.move(to: from)
                        path.addLine(to: to)
                    }
                    .stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    OverlayArrowHead(tip: to, from: from)
                        .fill(accent)
                }
            }
        }
    }

    private func labelShape(_ entry: Entry) -> some View {
        Group {
            if let text = entry.item.text {
                Text(text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(OverlayPalette.readableText(for: entry.item))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(OverlayPalette.accent(for: entry.item)))
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .position(labelAnchor(entry.item))
            }
        }
    }

    private func spotlightShape(_ entry: Entry) -> some View {
        Group {
            if let rect = entry.item.rect {
                let cutout = localRect(rect).insetBy(dx: -6, dy: -6)
                ZStack {
                    OverlaySpotlightShape(cutout: cutout)
                        .fill(Color.black.opacity(0.35), style: FillStyle(eoFill: true))
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(OverlayPalette.accent(for: entry.item), lineWidth: 2.5)
                        .frame(width: cutout.width, height: cutout.height)
                        .position(x: cutout.midX, y: cutout.midY)
                }
            }
        }
    }

    private func haloShape(_ entry: Entry) -> some View {
        Group {
            if let center = haloCenter(entry.item) {
                let accent = OverlayPalette.accent(for: entry.item)
                let radius = haloRadius(entry.item)
                ZStack {
                    Circle()
                        .fill(RadialGradient(
                            colors: [accent.opacity(0.55), accent.opacity(0)],
                            center: .center,
                            startRadius: 1,
                            endRadius: radius
                        ))
                    Circle()
                        .stroke(accent, lineWidth: 2)
                }
                .frame(width: radius * 2, height: radius * 2)
                .position(center)
            }
        }
    }

    private func captionShape(_ entry: Entry) -> some View {
        Group {
            if let text = entry.item.text {
                Text("\(entry.captionNumber). \(text)")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(OverlayPalette.readableText(for: entry.item))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10).fill(OverlayPalette.accent(for: entry.item)))
                    .shadow(color: .black.opacity(0.45), radius: 3)
                    .position(
                        x: screenFrame.width / 2,
                        y: screenFrame.height - 34 - Double(entry.captionNumber - 1) * 46
                    )
            }
        }
    }

    // MARK: - Geometry helpers

    private func localPoint(_ p: Point) -> CGPoint {
        CGPoint(x: p.x - screenFrame.x, y: p.y - screenFrame.y)
    }

    private func localRect(_ r: Rect) -> CGRect {
        CGRect(x: r.x - screenFrame.x, y: r.y - screenFrame.y, width: r.width, height: r.height)
    }

    private func localCenter(of r: Rect) -> CGPoint {
        CGPoint(x: r.x - screenFrame.x + r.width / 2, y: r.y - screenFrame.y + r.height / 2)
    }

    private func labelAnchor(_ item: OverlayItem) -> CGPoint {
        if let p = item.points?.first { return localPoint(p) }
        if let r = item.rect {
            return CGPoint(x: r.x - screenFrame.x + r.width / 2, y: r.y - screenFrame.y - 14)
        }
        return CGPoint(x: screenFrame.width / 2, y: screenFrame.height / 2)
    }

    private func haloCenter(_ item: OverlayItem) -> CGPoint? {
        if let p = item.points?.first { return localPoint(p) }
        if let r = item.rect { return localCenter(of: r) }
        return nil
    }

    private func haloRadius(_ item: OverlayItem) -> CGFloat {
        if let r = item.rect { return max(r.width, r.height) / 2 + 12 }
        return 36
    }
}

/// Full dim layer with an even-odd cut-out around the spotlighted rect.
private struct OverlaySpotlightShape: Shape {
    let cutout: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        path.addRoundedRect(in: cutout, cornerSize: CGSize(width: 10, height: 10))
        return path
    }
}

/// Filled arrowhead pointing from `from` toward `tip`.
private struct OverlayArrowHead: Shape {
    let tip: CGPoint
    let from: CGPoint
    var size: CGFloat = 18

    func path(in rect: CGRect) -> Path {
        let dx = tip.x - from.x
        let dy = tip.y - from.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 0 else { return Path() }
        let ux = dx / length
        let uy = dy / length
        let base = CGPoint(x: tip.x - size * ux, y: tip.y - size * uy)
        let half = size * 0.45
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: base.x - half * uy, y: base.y + half * ux))
        path.addLine(to: CGPoint(x: base.x + half * uy, y: base.y - half * ux))
        path.closeSubpath()
        return path
    }
}
