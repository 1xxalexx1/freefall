import XCTest
import Safety

final class ConfirmationPhraseTests: XCTestCase {
    func testApprovalPhrases() {
        for phrase in ["Yes", "yes please", "Confirm", "confirm it", "go ahead", "Go ahead, do it",
                       "do it", "OK", "okay", "sure", "proceed", "yeah", "yep", "approve"] {
            XCTAssertEqual(ConfirmationPhrase.parse(phrase), .approve, "expected approve for '\(phrase)'")
        }
    }

    func testDenialPhrases() {
        for phrase in ["No", "no thanks", "cancel", "stop", "deny", "abort", "nope", "Stop it"] {
            XCTAssertEqual(ConfirmationPhrase.parse(phrase), .deny, "expected deny for '\(phrase)'")
        }
    }

    func testDenialWinsOverApproval() {
        XCTAssertEqual(ConfirmationPhrase.parse("don't do it"), .deny)
        XCTAssertEqual(ConfirmationPhrase.parse("don't"), .deny)
        XCTAssertEqual(ConfirmationPhrase.parse("dont send it"), .deny)
        XCTAssertEqual(ConfirmationPhrase.parse("do not proceed"), .deny)
        XCTAssertEqual(ConfirmationPhrase.parse("no, go ahead"), .deny)
    }

    func testWordBoundaryMatching() {
        XCTAssertEqual(ConfirmationPhrase.parse("sender"), .none)
        XCTAssertEqual(ConfirmationPhrase.parse("stopped by the post office"), .none)
        XCTAssertEqual(ConfirmationPhrase.parse("confirmation"), .none)
        XCTAssertEqual(ConfirmationPhrase.parse("tokyo"), .none)
    }

    func testUnknownPhrasesAreNone() {
        for phrase in ["", "maybe later", "what's the weather", "hmm", "ask me tomorrow"] {
            XCTAssertEqual(ConfirmationPhrase.parse(phrase), .none, "expected none for '\(phrase)'")
        }
    }
}
