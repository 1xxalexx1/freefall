import XCTest
@testable import Voice

final class PartialTranscriptStabilizerTests: XCTestCase {
    func testChangingTextStaysUnstable() {
        var stabilizer = PartialTranscriptStabilizer(stabilityWindowMs: 350, minWords: 3)

        let r1 = stabilizer.update(text: "open safari and", at: 1.0)
        XCTAssertEqual(r1.text, "open safari and")
        XCTAssertFalse(r1.isStable)

        let r2 = stabilizer.update(text: "open safari and search", at: 1.5)
        XCTAssertEqual(r2.text, "open safari and search")
        XCTAssertFalse(r2.isStable)

        let r3 = stabilizer.update(text: "open safari and search news", at: 2.0)
        XCTAssertEqual(r3.text, "open safari and search news")
        XCTAssertFalse(r3.isStable)
    }

    func testUnchangedThreeOrMoreWordsBecomesStableAfterWindow() {
        var stabilizer = PartialTranscriptStabilizer(stabilityWindowMs: 350, minWords: 3)

        XCTAssertFalse(stabilizer.update(text: "click the submit button", at: 10.0).isStable)
        // 300 ms elapsed: still unstable
        XCTAssertFalse(stabilizer.update(text: "click the submit button", at: 10.300).isStable)
        // 350 ms elapsed: stable
        let stable = stabilizer.update(text: "click the submit button", at: 10.350)
        XCTAssertEqual(stable.text, "click the submit button")
        XCTAssertTrue(stable.isStable)
    }

    func testShortTextNeedsSentencePunctuationToStabilize() {
        var stabilizer = PartialTranscriptStabilizer(stabilityWindowMs: 350, minWords: 3)

        // Two words without punctuation never stabilize
        XCTAssertFalse(stabilizer.update(text: "open safari", at: 1.0).isStable)
        XCTAssertFalse(stabilizer.update(text: "open safari", at: 2.0).isStable)

        // One word with sentence punctuation stabilizes after window
        XCTAssertFalse(stabilizer.update(text: "Stop.", at: 3.0).isStable)
        XCTAssertTrue(stabilizer.update(text: "Stop.", at: 3.4).isStable)

        // Exclamation and question marks also qualify
        XCTAssertFalse(stabilizer.update(text: "Yes!", at: 4.0).isStable)
        XCTAssertTrue(stabilizer.update(text: "Yes!", at: 4.4).isStable)

        XCTAssertFalse(stabilizer.update(text: "Ready?", at: 5.0).isStable)
        XCTAssertTrue(stabilizer.update(text: "Ready?", at: 5.4).isStable)
    }

    func testEmptyOrWhitespaceStaysUnstable() {
        var stabilizer = PartialTranscriptStabilizer(stabilityWindowMs: 100, minWords: 3)
        XCTAssertFalse(stabilizer.update(text: "", at: 1.0).isStable)
        XCTAssertFalse(stabilizer.update(text: "", at: 2.0).isStable)
        XCTAssertFalse(stabilizer.update(text: "   ", at: 3.0).isStable)
        XCTAssertFalse(stabilizer.update(text: "   ", at: 4.0).isStable)
    }

    func testResetClearsState() {
        var stabilizer = PartialTranscriptStabilizer(stabilityWindowMs: 350, minWords: 3)

        XCTAssertFalse(stabilizer.update(text: "open safari now", at: 1.0).isStable)
        XCTAssertTrue(stabilizer.update(text: "open safari now", at: 1.5).isStable)

        stabilizer.reset()

        // Same text after reset must wait for a fresh stability window
        XCTAssertFalse(stabilizer.update(text: "open safari now", at: 1.6).isStable)
        XCTAssertFalse(stabilizer.update(text: "open safari now", at: 1.9).isStable)
        XCTAssertTrue(stabilizer.update(text: "open safari now", at: 2.0).isStable)
    }
}
