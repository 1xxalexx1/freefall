import XCTest
import FreefallCore
import Orchestrator

final class SpeculativeIntentRouterTests: XCTestCase {

    func testLeadingAppExtractionFromPartialTranscripts() {
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "can you go open blender and uh"), "Blender")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "open blender and add a cube"), "Blender")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "launch safari..."), "Safari")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "switch to zen and search"), "Zen")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "go to finder and open downloads"), "Finder")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "open excalidraw"), "Excalidraw")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "hey freefall please open visual studio code and open terminal"), "Visual Studio Code")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "open Safari, search for Hacker News"), "Safari")
        XCTAssertEqual(SpeculativeIntentRouter.leadingAppToPreFocus(from: "bring up Activity Monitor then check CPU"), "Activity Monitor")
    }

    func testRejectsVaguePronounsAndNonAppTargets() {
        let rejected = [
            "open it",
            "open this",
            "open that",
            "open a",
            "open the",
            "open my",
            "open a new tab",
            "open the file",
            "launch it and run",
            "switch to the other tab",
            "open https://example.com",
            "open google.com",
            "open /tmp/test.txt",
            "open",
            "open b",
            "click the save button",
            "",
        ]
        for input in rejected {
            XCTAssertNil(SpeculativeIntentRouter.leadingAppToPreFocus(from: input), "Expected nil leadingApp for '\(input)'")
            XCTAssertNil(SpeculativeIntentRouter.directFastPath(for: input), "Expected nil directFastPath for '\(input)'")
        }
    }

    func testDirectFastPathMatchesOnlyPureSingleAppCommands() {
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "open Safari"), "Safari")
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "open blender"), "Blender")
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "launch Excalidraw"), "Excalidraw")
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "switch to Zen"), "Zen")
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "go to Finder"), "Finder")
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "please open Blender."), "Blender")
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "open safari app"), "Safari")
        XCTAssertEqual(SpeculativeIntentRouter.directFastPath(for: "open Visual Studio Code"), "Visual Studio Code")

        // Follow-up clauses must NOT take the direct fast-path.
        let withFollowUp = [
            "open Safari and go to news",
            "open Blender then delete the cube",
            "launch Safari to check Hacker News",
            "open Finder for screenshots",
            "open Safari in private mode",
            "open Safari, search for Hacker News, and open the top post",
            "can you go open blender and uh",
        ]
        for input in withFollowUp {
            XCTAssertNil(SpeculativeIntentRouter.directFastPath(for: input), "Expected nil directFastPath for '\(input)'")
        }
    }

    func testPrefocusTrackerDeduplicatesPerUtterance() {
        var tracker = SpeculativeIntentRouter.PrefocusTracker()

        XCTAssertNil(tracker.nextAppToPreFocus(from: "can you open"))
        XCTAssertEqual(tracker.nextAppToPreFocus(from: "can you open blender"), "Blender")
        XCTAssertNil(tracker.nextAppToPreFocus(from: "can you open blender and"))
        XCTAssertNil(tracker.nextAppToPreFocus(from: "can you open blender and add a cube"))

        // After reset (next utterance), the same app can be pre-focused again.
        tracker.reset()
        XCTAssertEqual(tracker.nextAppToPreFocus(from: "open blender and render"), "Blender")
    }

    func testDefaultSystemPromptIsCompactAndAntiYapping() {
        for mode in [AgentMode.act, AgentMode.guide] {
            let prompt = SessionOrchestrator.defaultSystemPrompt(mode: mode)
            let wordCount = prompt.split(whereSeparator: \.isWhitespace).count
            XCTAssertLessThan(wordCount, 180, "System prompt for \(mode) should be <180 words, got \(wordCount)")
            XCTAssertTrue(prompt.contains("NEVER narrate obvious completed actions"))
            XCTAssertTrue(prompt.contains("desktop_say"))
            XCTAssertTrue(prompt.contains("desktop_done"))
        }
    }
}
