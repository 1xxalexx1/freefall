import XCTest
@testable import FreefallCore

final class DesktopToolTests: XCTestCase {
    func testToolNames() {
        XCTAssertEqual(DesktopToolRegistry.toolNames, [
            "desktop_observe", "desktop_act_batch", "desktop_annotate",
            "desktop_clear_annotations", "desktop_request_confirmation", "desktop_say", "desktop_done",
        ])
        for t in DesktopToolRegistry.tools {
            XCTAssertFalse(t.description.isEmpty)
            XCTAssertEqual(t.inputSchema["type"], "object")
        }
    }

    func testDecodeSay() throws {
        XCTAssertEqual(try DesktopToolRegistry.decode(name: "desktop_say", argumentsJSON: #"{"message":"hi","duration_ms":2000}"#),
                       .say(SayRequest(message: "hi", durationMs: 2000)))
        XCTAssertEqual(try DesktopToolRegistry.decode(name: "desktop_say", argumentsJSON: #"{"message":"hi"}"#),
                       .say(SayRequest(message: "hi")))
        XCTAssertThrowsError(try DesktopToolRegistry.decode(name: "desktop_say", argumentsJSON: "{}"))
    }

    func testDecodeEachTool() throws {
        XCTAssertEqual(try DesktopToolRegistry.decode(name: "desktop_observe", argumentsJSON: #"{"mode":"ax+vision","crop":{"x":1,"y":2,"width":3,"height":4}}"#),
                       .observe(ObserveRequest(mode: .axVision, crop: Rect(x: 1, y: 2, width: 3, height: 4))))
        XCTAssertEqual(try DesktopToolRegistry.decode(name: "desktop_observe", argumentsJSON: #"{"mode":"window_vision"}"#),
                       .observe(ObserveRequest(mode: .windowVision)))

        let batch = try DesktopToolRegistry.decode(name: "desktop_act_batch", argumentsJSON: """
        {"cursor_speed":"human","steps":[
          {"action":"focus_app","bundle_id_or_name":"Safari"},
          {"action":"hotkey","keys":["cmd","l"],"assertion":{"expect_focused_app":"Safari"}},
          {"action":"type_text","text":"github.com","submit":true},
          {"action":"click_element","id":"e3"},
          {"action":"click_xy","x":10,"y":20,"button":"right","clicks":2},
          {"action":"drag","from":{"x":0,"y":0},"to":{"x":5,"y":5}}
        ]}
        """)
        guard case .actBatch(let req) = batch else { return XCTFail("wrong case") }
        XCTAssertEqual(req.cursorSpeed, .human)
        XCTAssertEqual(req.steps.count, 6)
        XCTAssertEqual(req.steps[1].assertion?.expectFocusedApp, "Safari")
        XCTAssertEqual(req.steps[3], .clickElement(id: "e3"))
        XCTAssertEqual(req.steps[4], .clickXY(x: 10, y: 20, button: .right, clicks: 2))

        let more = try DesktopToolRegistry.decode(name: "desktop_act_batch", argumentsJSON:
            #"{"steps":[{"action":"scroll","dx":0,"dy":-120,"at":{"x":1,"y":1}},{"action":"wait","ms":250,"assertion":{"wait_for_change_ms":500}}]}"#)
        guard case .actBatch(let r2) = more else { return XCTFail() }
        XCTAssertEqual(r2.steps[0], .scroll(dx: 0, dy: -120, at: Point(x: 1, y: 1)))
        XCTAssertEqual(r2.steps[1].assertion?.waitForChangeMs, 500)

        let ann = try DesktopToolRegistry.decode(name: "desktop_annotate", argumentsJSON:
            ##"{"duration_ms":2000,"items":[{"id":"a","kind":"cursor_halo","points":[{"x":1,"y":2}]},{"kind":"box","rect":{"x":0,"y":0,"width":9,"height":9},"text":"hi","color":"#FF0000"}]}"##)
        guard case .annotate(let a) = ann else { return XCTFail() }
        XCTAssertEqual(a.durationMs, 2000)
        XCTAssertEqual(a.items[0].kind, .cursorHalo)
        XCTAssertEqual(a.items[1].color, "#FF0000")

        XCTAssertEqual(try DesktopToolRegistry.decode(name: "desktop_clear_annotations", argumentsJSON: ""), .clearAnnotations)
        XCTAssertEqual(try DesktopToolRegistry.decode(name: "desktop_request_confirmation", argumentsJSON:
            #"{"summary":"Delete file","risk":"high","details":"rm"}"#),
                       .requestConfirmation(ConfirmationRequest(summary: "Delete file", risk: .high, details: "rm")))
        XCTAssertEqual(try DesktopToolRegistry.decode(name: "desktop_done", argumentsJSON: #"{"summary":"ok"}"#),
                       .done(DoneRequest(summary: "ok")))
    }

    func testDecodeErrors() {
        XCTAssertThrowsError(try DesktopToolRegistry.decode(name: "nope", argumentsJSON: "{}")) {
            XCTAssertEqual($0 as? DesktopToolError, .unknownTool("nope"))
        }
        XCTAssertThrowsError(try DesktopToolRegistry.decode(name: "desktop_done", argumentsJSON: "{}")) {
            guard case .invalidArguments(let tool, _)? = $0 as? DesktopToolError else { return XCTFail() }
            XCTAssertEqual(tool, "desktop_done")
        }
        XCTAssertThrowsError(try DesktopToolRegistry.decode(name: "desktop_act_batch", argumentsJSON: #"{"steps":[{"action":"explode"}]}"#))
    }

    func testBatchSizeValidation() throws {
        XCTAssertThrowsError(try ActionBatchRequest(steps: [])) {
            XCTAssertEqual($0 as? DesktopToolError, .invalidStepCount(0))
        }
        let seven = Array(repeating: ActionStep.wait(ms: 1), count: 7)
        XCTAssertThrowsError(try ActionBatchRequest(steps: seven)) {
            XCTAssertEqual($0 as? DesktopToolError, .invalidStepCount(7))
        }
        XCTAssertNoThrow(try ActionBatchRequest(steps: [.wait(ms: 1)]))
        XCTAssertNoThrow(try ActionBatchRequest(steps: Array(seven.prefix(6))))

        XCTAssertThrowsError(try DesktopToolRegistry.decode(name: "desktop_act_batch", argumentsJSON: #"{"steps":[]}"#)) {
            XCTAssertEqual($0 as? DesktopToolError, .invalidStepCount(0))
        }
        let sevenJSON = "{\"steps\":[" + Array(repeating: #"{"action":"wait","ms":1}"#, count: 7).joined(separator: ",") + "]}"
        XCTAssertThrowsError(try DesktopToolRegistry.decode(name: "desktop_act_batch", argumentsJSON: sevenJSON)) {
            XCTAssertEqual($0 as? DesktopToolError, .invalidStepCount(7))
        }
    }

    func testSnakeCaseWireFormatRoundTrip() throws {
        let step = ActionStep.focusApp(bundleIDOrName: "Safari", assertion: ActionAssertion(expectFocusedApp: "Safari", expectAXElement: "e1", waitForChangeMs: 100))
        let req = try ActionBatchRequest(steps: [step, .typeText(text: "x", submit: true)], cursorSpeed: .instant)
        let data = try JSONEncoder().encode(req)
        let json = try JSONValue.parse(String(decoding: data, as: UTF8.self))
        XCTAssertEqual(json["cursor_speed"], "instant")
        let first = try XCTUnwrap(json["steps"]?.arrayValue?.first)
        XCTAssertEqual(first["action"], "focus_app")
        XCTAssertEqual(first["bundle_id_or_name"], "Safari")
        XCTAssertEqual(first["assertion"]?["expect_focused_app"], "Safari")
        XCTAssertEqual(first["assertion"]?["expect_ax_element"], "e1")
        XCTAssertEqual(first["assertion"]?["wait_for_change_ms"], 100)
        XCTAssertNil(json["cursorSpeed"])
        XCTAssertEqual(try JSONDecoder().decode(ActionBatchRequest.self, from: data), req)

        let result = ActionBatchResult(completed: 2, total: 4, failedStep: 2, message: "boom")
        let rj = try JSONValue.parse(String(decoding: JSONEncoder().encode(result), as: UTF8.self))
        XCTAssertEqual(rj["failed_step"], 2)
        XCTAssertEqual(try JSONDecoder().decode(ActionBatchResult.self, from: JSONEncoder().encode(result)), result)

        let ann = AnnotateRequest(items: [OverlayItem(kind: .stepCaption, text: "1")], durationMs: 5)
        let aj = try JSONValue.parse(String(decoding: JSONEncoder().encode(ann), as: UTF8.self))
        XCTAssertEqual(aj["duration_ms"], 5)
        XCTAssertEqual(aj["items"]?.arrayValue?.first?["kind"], "step_caption")
        XCTAssertEqual(try JSONDecoder().decode(AnnotateRequest.self, from: JSONEncoder().encode(ann)), ann)
    }

    func testJSONValueRoundTrip() throws {
        let v: JSONValue = ["a": [1, 2.5, "s", true, nil], "b": ["c": "d"]]
        let back = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(v))
        XCTAssertEqual(back, v)
    }
}
