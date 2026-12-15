import XCTest
import FreefallCore
import Safety
@testable import Perception

final class AXPrunerTests: XCTestCase {
    let window = Rect(x: 0, y: 0, width: 1000, height: 800)
    let policy = RedactionPolicy(blocklist: ["com.1password.1password"])

    func node(_ role: String, _ title: String? = nil, value: String? = nil, frame: Rect, subrole: String? = nil,
              actions: [String] = [], children: [AXNodeSnapshot] = []) -> AXNodeSnapshot {
        AXNodeSnapshot(role: role, subrole: subrole, title: title, value: value, frame: frame, actions: actions, children: children)
    }

    func testKeepsInteractiveAndTextDropsInvisibleAndEmpty() {
        let tree = node("AXWindow", "Doc", frame: window, children: [
            node("AXButton", "Search", frame: Rect(x: 410, y: 22, width: 60, height: 24)),
            node("AXStaticText", value: "Hello", frame: Rect(x: 10, y: 10, width: 50, height: 10)),
            node("AXGroup", frame: Rect(x: 0, y: 0, width: 100, height: 100)),                       // no text, not interactive
            node("AXButton", "Offscreen", frame: Rect(x: 5000, y: 5000, width: 20, height: 20)),      // outside window
            node("AXButton", "ZeroSize", frame: Rect(x: 10, y: 10, width: 0, height: 0)),             // zero size
            node("AXScrollBar", frame: Rect(x: 990, y: 0, width: 10, height: 800)),                   // noise
        ])
        let t = AXNodePruner.prune(root: tree, windowFrame: window, redaction: policy)
        XCTAssertEqual(t.nodes.map(\.id), ["e1", "e2", "e3"])
        XCTAssertEqual(t.nodes.map(\.role), ["window", "button", "statictext"])
        XCTAssertEqual(t.nodes[2].label, "Hello")
        XCTAssertNil(t.nodes[2].value)
        XCTAssertEqual(t.interactiveCount, 1)
        XCTAssertEqual(t.render().split(separator: "\n")[1], "e2 button \"Search\" (410,22,60,24)")
    }

    func testPressActionMakesGroupInteractive() {
        let tree = node("AXWindow", "W", frame: window, children: [
            node("AXGroup", frame: Rect(x: 0, y: 0, width: 50, height: 50), actions: ["AXPress"])
        ])
        let t = AXNodePruner.prune(root: tree, windowFrame: window, redaction: policy)
        XCTAssertEqual(t.interactiveCount, 1)
    }

    func testSecureFieldIsRedacted() {
        let tree = node("AXWindow", "Login", frame: window, children: [
            node("AXTextField", "Password", value: "hunter2", frame: Rect(x: 1, y: 1, width: 100, height: 20), subrole: "AXSecureTextField"),
            node("AXSecureTextField", "PIN", value: "1234", frame: Rect(x: 1, y: 30, width: 100, height: 20)),
        ])
        let t = AXNodePruner.prune(root: tree, windowFrame: window, redaction: policy)
        let secure = t.nodes.filter(\.isSecure)
        XCTAssertEqual(secure.count, 2)
        for n in secure { XCTAssertNil(n.value); XCTAssertEqual(n.label, "secure field"); XCTAssertTrue(n.isInteractive) }
        let rendered = t.render()
        XCTAssertFalse(rendered.contains("hunter2"))
        XCTAssertFalse(rendered.contains("1234"))
        XCTAssertFalse(rendered.contains("Password"))
        for n in secure {
            XCTAssertTrue(n.renderedLine().contains("[secure]"), "Expected [secure] flag in \(n.renderedLine())")
        }
    }

    func testValueSnippetCappedAt80() {
        let long = String(repeating: "x", count: 300)
        let tree = node("AXWindow", "W", frame: window, children: [
            node("AXTextField", "Notes", value: long, frame: Rect(x: 1, y: 1, width: 100, height: 20))
        ])
        let t = AXNodePruner.prune(root: tree, windowFrame: window, redaction: policy)
        XCTAssertEqual(t.nodes[1].value?.count, 80)
    }

    func testCapsAndTruncation() {
        let kids = (0..<50).map { node("AXButton", "b\($0)", frame: Rect(x: Double($0), y: 0, width: 5, height: 5)) }
        let tree = node("AXWindow", "W", frame: window, children: kids)
        let capped = AXNodePruner.prune(root: tree, windowFrame: window, maxNodes: 10, redaction: policy)
        XCTAssertEqual(capped.nodes.count, 10)
        XCTAssertTrue(capped.truncated)

        let deep = node("AXWindow", "W", frame: window, children: [
            node("AXGroup", frame: window, children: [node("AXButton", "deep", frame: Rect(x: 1, y: 1, width: 5, height: 5))])
        ])
        let shallow = AXNodePruner.prune(root: deep, windowFrame: window, maxDepth: 1, redaction: policy)
        XCTAssertFalse(shallow.nodes.contains { $0.label == "deep" })
        XCTAssertTrue(shallow.truncated)
        let full = AXNodePruner.prune(root: deep, windowFrame: window, maxDepth: 5, redaction: policy)
        XCTAssertTrue(full.nodes.contains { $0.label == "deep" })
        XCTAssertFalse(full.truncated)
    }

    func testIDsAreDeterministicDepthFirst() {
        let tree = AXPrunerTests.syntheticTree(count: 120)
        let a = AXNodePruner.prune(root: tree, windowFrame: window, redaction: policy)
        let b = AXNodePruner.prune(root: tree, windowFrame: window, redaction: policy)
        XCTAssertEqual(a.nodes, b.nodes)
        XCTAssertEqual(a.render(), b.render())
        XCTAssertEqual(a.nodes.enumerated().map { "e\($0.offset + 1)" }, a.nodes.map(\.id))
    }

    func testHandlesMapToKeptIDs() {
        let h = ElementHandle(frameProvider: { Rect(x: 1, y: 2, width: 3, height: 4) })
        var btn = node("AXButton", "Go", frame: Rect(x: 1, y: 1, width: 5, height: 5))
        btn.handle = h
        let tree = node("AXWindow", "W", frame: window, children: [btn])
        let t = AXNodePruner.prune(root: tree, windowFrame: window, redaction: policy)
        XCTAssertEqual(t.handles["e2"], h)
        let index = LiveElementIndex()
        index.replace(with: t.handles)
        XCTAssertEqual(index.currentFrame(of: "e2"), Rect(x: 1, y: 2, width: 3, height: 4))
        XCTAssertEqual(index.currentCenter(of: "e2"), Point(x: 2.5, y: 4))
        XCTAssertNil(index.currentFrame(of: "e9"))
        index.clear()
        XCTAssertNil(index.currentFrame(of: "e2"))
    }

    func testLiveIndexTracksLayoutShift() {
        final class Box: @unchecked Sendable { var r = Rect(x: 0, y: 0, width: 10, height: 10) }
        let box = Box()
        let h = ElementHandle(frameProvider: { box.r })
        let index = LiveElementIndex()
        index.replace(with: ["e1": h])
        box.r = Rect(x: 100, y: 200, width: 10, height: 10)
        XCTAssertEqual(index.currentCenter(of: "e1"), Point(x: 105, y: 205))
    }

    /// 500 nodes, must prune in < 15 ms even in debug (CI machines may be slower, but the algorithm is O(n)).
    func testPrunes500NodesUnder15ms() {
        let tree = AXPrunerTests.syntheticTree(count: 500)
        XCTAssertEqual(AXPrunerTests.countNodes(tree), 500)
        for _ in 0..<3 { _ = AXNodePruner.prune(root: tree, windowFrame: window, maxNodes: 500, redaction: policy) }   // warm-up
        let clock = ContinuousClock()
        var best = Duration.seconds(10)
        var kept = 0
        for _ in 0..<5 {
            let start = clock.now
            let t = AXNodePruner.prune(root: tree, windowFrame: window, maxNodes: 500, redaction: policy)
            best = min(best, clock.now - start)
            kept = t.nodes.count
        }
        XCTAssertGreaterThan(kept, 100)
        XCTAssertLessThan(best, .milliseconds(15), "prune took \(best)")
    }

    static func countNodes(_ n: AXNodeSnapshot) -> Int { 1 + n.children.reduce(0) { $0 + countNodes($1) } }

    /// Window -> groups of ~9 children mixing buttons, text, empty groups, off-window and secure nodes. Exactly `count` nodes.
    static func syntheticTree(count: Int) -> AXNodeSnapshot {
        var made = 1
        var groups: [AXNodeSnapshot] = []
        var g = 0
        while made < count {
            var kids: [AXNodeSnapshot] = []
            made += 1   // the group itself
            for i in 0..<9 where made < count {
                made += 1
                let f = Rect(x: Double(i * 40), y: Double(g * 20), width: 36, height: 16)
                switch i % 5 {
                case 0: kids.append(AXNodeSnapshot(role: "AXButton", title: "Button \(g)-\(i)", frame: f))
                case 1: kids.append(AXNodeSnapshot(role: "AXStaticText", value: "Label \(g)-\(i)", frame: f))
                case 2: kids.append(AXNodeSnapshot(role: "AXGroup", frame: f))
                case 3: kids.append(AXNodeSnapshot(role: "AXButton", title: "Away", frame: Rect(x: 9000, y: 9000, width: 10, height: 10)))
                default: kids.append(AXNodeSnapshot(role: "AXTextField", title: "Field", value: "text value \(i)", frame: f))
                }
            }
            groups.append(AXNodeSnapshot(role: "AXGroup", frame: Rect(x: 0, y: Double(g * 20), width: 400, height: 20), children: kids))
            g += 1
        }
        return AXNodeSnapshot(role: "AXWindow", title: "Synthetic", frame: Rect(x: 0, y: 0, width: 1000, height: 800), children: groups)
    }
}
