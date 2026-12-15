import Testing
import CoreGraphics
import FreefallCore
@testable import Control

@Suite struct CGEventPosterTests {
    private func tag(_ e: CGEvent?) -> Int64? { e?.getIntegerValueField(.eventSourceUserData) }

    @Test func everyBuiltEventCarriesSyntheticTag() {
        let p = Point(x: 5, y: 6)
        var events: [CGEvent?] = [CGEventPoster.makeMoveEvent(to: p), CGEventPoster.makeScrollEvent(dx: 1, dy: -3),
                                  CGEventPoster.makeKeyEvent(keyCode: 0, down: true, flags: [], unicode: "世")]
        for b in MouseButton.allCases {
            for a in [ButtonAction.down, .up] { events.append(CGEventPoster.makeButtonEvent(a, button: b, clickState: 2, at: p)) }
            events.append(CGEventPoster.makeDragEvent(to: p, button: b))
        }
        #expect(events.count == 3 + 9)
        for e in events { #expect(tag(e) == SyntheticEventTag.value) }
    }
    @Test func buttonEventCarriesClickStateAndFlagsMap() {
        let e = CGEventPoster.makeButtonEvent(.down, button: .left, clickState: 2, at: Point(x: 1, y: 1))
        #expect(e?.getIntegerValueField(.mouseEventClickState) == 2)
        let k = CGEventPoster.makeKeyEvent(keyCode: 17, down: true, flags: [.command, .shift], unicode: nil)
        #expect(k?.flags.contains(.maskCommand) == true && k?.flags.contains(.maskShift) == true)
        #expect(k?.getIntegerValueField(.keyboardEventKeycode) == 17)
    }
}
