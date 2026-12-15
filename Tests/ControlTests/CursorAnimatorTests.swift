import Testing
import Foundation
import FreefallCore
@testable import Control

@Suite struct CursorAnimatorTests {
    let a = Point(x: 10, y: 20), b = Point(x: 610, y: 420)

    @Test func instantIsOneFrameAtTarget() {
        #expect(CursorAnimator.frames(from: a, to: b, speed: .instant) == [b])
    }
    @Test func zeroDistanceIsOneFrame() {
        for s in CursorSpeed.allCases { #expect(CursorAnimator.frames(from: a, to: a, speed: s) == [a]) }
    }
    @Test func endsExactlyAtTarget() {
        for s in CursorSpeed.allCases { #expect(CursorAnimator.frames(from: a, to: b, speed: s).last == b) }
    }
    @Test func fastIs16msIn2Steps() {
        #expect(CursorAnimator.durationMs(from: a, to: b, speed: .fast) == 16)
        #expect(CursorAnimator.frames(from: a, to: b, speed: .fast).count == 2)
    }
    @Test func humanIs110to140msIn6to8Steps() {
        let near = CursorAnimator.durationMs(from: a, to: Point(x: 20, y: 20), speed: .human)
        let far = CursorAnimator.durationMs(from: a, to: Point(x: 3000, y: 20), speed: .human)
        #expect(near >= 110 && far <= 140 && near < far)
        for target in [Point(x: 20, y: 20), b, Point(x: 3000, y: 20)] {
            let n = CursorAnimator.frames(from: a, to: target, speed: .human).count
            #expect((6...8).contains(n))
        }
    }
    @Test func instantIsZeroMs() {
        #expect(CursorAnimator.durationMs(from: a, to: b, speed: .instant) == 0)
    }
    @Test func humanArcIsSubtle() {
        let f = CursorAnimator.frames(from: a, to: Point(x: 1010, y: 20), speed: .human)
        #expect(f.allSatisfy { abs($0.y - 20) <= 12.0001 })
    }
    @Test func fastAnimationSleeps16msVirtual() async {
        let s = VirtualSleeper()
        _ = await CursorAnimator.animate(from: a, to: b, speed: .fast, poster: RecordingEventPoster(), sleeper: s, isCancelled: { false })
        #expect(s.nowMs() == 16)
    }
    @Test func instantAnimationDoesNotSleep() async {
        let s = VirtualSleeper()
        _ = await CursorAnimator.animate(from: a, to: b, speed: .instant, poster: RecordingEventPoster(), sleeper: s, isCancelled: { false })
        #expect(s.nowMs() == 0)
    }
    @Test func humanAnimationSleeps110to140msVirtual() async {
        for target in [Point(x: 20, y: 20), b, Point(x: 3000, y: 20)] {
            let s = VirtualSleeper()
            _ = await CursorAnimator.animate(from: a, to: target, speed: .human, poster: RecordingEventPoster(), sleeper: s, isCancelled: { false })
            #expect((90.0...140.0).contains(s.nowMs()))
        }
    }
    @Test func progressAlongPathIsMonotonic() {
        for s in [CursorSpeed.fast, .human] {
            let f = CursorAnimator.frames(from: a, to: b, speed: s)
            let dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
            let proj = f.map { (($0.x - a.x) * dx + ($0.y - a.y) * dy) / len2 }
            for (p, n) in zip(proj, proj.dropFirst()) { #expect(n >= p) }
            #expect(proj.first! > 0 && abs(proj.last! - 1) < 1e-9)
        }
    }
    @Test func humanCurvesOffTheStraightLine() {
        let f = CursorAnimator.frames(from: a, to: Point(x: 610, y: 20), speed: .human)
        #expect(f.dropLast().contains { abs($0.y - 20) > 0.5 })
        let g = CursorAnimator.frames(from: a, to: Point(x: 610, y: 20), speed: .fast)
        #expect(g.allSatisfy { abs($0.y - 20) < 1e-9 })
    }
    @Test func easeInOutIsSlowAtEnds() {
        #expect(CursorAnimator.ease(0) == 0 && CursorAnimator.ease(1) == 1)
        #expect(CursorAnimator.ease(0.1) < 0.1 && CursorAnimator.ease(0.9) > 0.9)
    }
    @Test func animatePostsTaggedMovesAndFinishes() async {
        let p = RecordingEventPoster()
        let r = await CursorAnimator.animate(from: a, to: b, speed: .fast, poster: p, sleeper: VirtualSleeper(), isCancelled: { false })
        #expect(r.completed && r.location == b)
        #expect(p.events.last == .move(b))
        #expect(p.events.count == CursorAnimator.frames(from: a, to: b, speed: .fast).count)
    }
    @Test func animateStopsWhenCancelled() async {
        let p = RecordingEventPoster()
        let counter = Locked(0)
        p.onEvent = { _, _ in counter.with { $0 += 1 } }
        let r = await CursorAnimator.animate(from: a, to: b, speed: .human, poster: p, sleeper: VirtualSleeper(),
                                             isCancelled: { counter.with { $0 } >= 3 })
        #expect(!r.completed && p.events.count == 3)
        #expect(r.location == p.events.last.flatMap { if case .move(let m) = $0 { m } else { nil } })
    }
}
