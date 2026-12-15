import Foundation
import FreefallCore

public struct CursorAnimationResult: Sendable, Equatable {
    /// Last location actually posted (target when `completed`, else the interrupted location).
    public var location: Point
    public var completed: Bool
    public init(location: Point, completed: Bool) { self.location = location; self.completed = completed }
}

/// Generates and plays back cursor paths. Frame generation is pure.
public enum CursorAnimator {
    public static let frameIntervalMs = 16
    /// `.fast` always takes this many steps (one frame interval apart).
    public static let fastSteps = 2
    /// `.fast` total duration.
    public static let fastDurationMs = 16
    /// `.human` step count bounds.
    public static let humanMinSteps = 6
    public static let humanMaxSteps = 8

    /// Total animation time for the move: instant 0ms, fast 16ms, human ~110-140ms (grows slightly with distance).
    public static func durationMs(from: Point, to: Point, speed: CursorSpeed) -> Int {
        let d = distance(from, to)
        guard d >= 0.5 else { return 0 }
        switch speed {
        case .instant: return 0
        case .fast: return fastDurationMs
        case .human: return Int((110 + 30 * min(d, 1000) / 1000).rounded())
        }
    }

    /// Number of posted frames for the move (1 for instant / zero distance).
    public static func frameCount(from: Point, to: Point, speed: CursorSpeed) -> Int {
        let duration = durationMs(from: from, to: to, speed: speed)
        guard duration > 0 else { return 1 }
        switch speed {
        case .instant: return 1
        case .fast: return fastSteps
        case .human:
            let n = Int((Double(duration) / Double(frameIntervalMs)).rounded())
            return min(humanMaxSteps, max(humanMinSteps, n))
        }
    }

    /// Points to post, in order. Always non-empty; last element is exactly `to`.
    /// instant (or zero distance) -> `[to]`. Eased in-out; `human` adds a subtle deterministic arc.
    public static func frames(from: Point, to: Point, speed: CursorSpeed) -> [Point] {
        let count = frameCount(from: from, to: to, speed: speed)
        guard count > 1 else { return [to] }
        let dx = to.x - from.x, dy = to.y - from.y
        let d = distance(from, to)
        let nx = -dy / d, ny = dx / d // unit normal
        let arc = speed == .human ? min(d * 0.03, 12) : 0
        var out: [Point] = []
        out.reserveCapacity(count)
        for i in 1...count {
            if i == count { out.append(to); break }
            let t = Double(i) / Double(count)
            let e = ease(t)
            let bend = arc * sin(Double.pi * e)
            out.append(Point(x: from.x + dx * e + nx * bend, y: from.y + dy * e + ny * bend))
        }
        return out
    }

    /// Cubic ease-in-out on 0...1.
    public static func ease(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    static func distance(_ a: Point, _ b: Point) -> Double { hypot(b.x - a.x, b.y - a.y) }

    /// Plays the path. Cancellation is checked before every frame. When `dragging` is set, frames are
    /// posted as drag events for that button instead of plain moves.
    public static func animate(from: Point, to: Point, speed: CursorSpeed,
                               poster: any EventPosting, sleeper: any Sleeping,
                               dragging: MouseButton? = nil,
                               isCancelled: @Sendable () -> Bool) async -> CursorAnimationResult {
        let path = frames(from: from, to: to, speed: speed)
        // Sleeps happen only *between* frames, so spread the duration over `count - 1` gaps.
        let interval = path.count > 1 ? max(1, durationMs(from: from, to: to, speed: speed) / (path.count - 1)) : 0
        var last = from
        for (i, p) in path.enumerated() {
            if isCancelled() { return CursorAnimationResult(location: last, completed: false) }
            if let button = dragging { poster.dragMouse(to: p, button: button) } else { poster.moveMouse(to: p) }
            last = p
            if i < path.count - 1 { await sleeper.sleep(ms: interval) }
        }
        return CursorAnimationResult(location: last, completed: true)
    }
}
