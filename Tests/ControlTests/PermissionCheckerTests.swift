import XCTest
@testable import Control

struct FakePermissionProvider: PermissionProviding {
    var statuses: [PermissionKind: PermissionStatus]
    var afterRequest: PermissionStatus = .granted
    func status(for kind: PermissionKind) -> PermissionStatus { statuses[kind] ?? .notDetermined }
    func request(_ kind: PermissionKind) async -> PermissionStatus { afterRequest }
}

final class PermissionCheckerTests: XCTestCase {
    func testSettingsURLs() {
        let base = "x-apple.systempreferences:com.apple.preference.security?"
        XCTAssertEqual(PermissionKind.accessibility.settingsURL.absoluteString, base + "Privacy_Accessibility")
        XCTAssertEqual(PermissionKind.screenRecording.settingsURL.absoluteString, base + "Privacy_ScreenCapture")
        XCTAssertEqual(PermissionKind.microphone.settingsURL.absoluteString, base + "Privacy_Microphone")
        XCTAssertEqual(PermissionKind.speechRecognition.settingsURL.absoluteString, base + "Privacy_SpeechRecognition")
    }

    func testFakeProviderStatusesAndRequest() async {
        let fake = FakePermissionProvider(statuses: [.accessibility: .granted, .microphone: .denied])
        XCTAssertEqual(fake.status(for: .accessibility), .granted)
        XCTAssertEqual(fake.status(for: .microphone), .denied)
        XCTAssertEqual(fake.status(for: .speechRecognition), .notDetermined)
        let all = fake.allStatuses()
        XCTAssertEqual(all.count, PermissionKind.allCases.count)
        XCTAssertEqual(all[.screenRecording], .notDetermined)
        let after = await fake.request(.microphone)
        XCTAssertEqual(after, .granted)
    }

    func testWindowListProbeDetectsCaptureAccess() {
        let own: Int32 = 100
        let titledOther: [String: Any] = ["kCGWindowOwnerPID": NSNumber(value: 200), "kCGWindowName": "Inbox", "kCGWindowOwnerName": "Mail"]
        let untitledOther: [String: Any] = ["kCGWindowOwnerPID": NSNumber(value: 201), "kCGWindowOwnerName": "Mail"]
        let titledOwn: [String: Any] = ["kCGWindowOwnerPID": NSNumber(value: own), "kCGWindowName": "Freefall"]
        let dock: [String: Any] = ["kCGWindowOwnerPID": NSNumber(value: 300), "kCGWindowName": "Dock", "kCGWindowOwnerName": "Dock"]
        XCTAssertTrue(SystemPermissionChecker.windowListShowsCaptureAccess([untitledOther, titledOther], ownPID: own))
        XCTAssertFalse(SystemPermissionChecker.windowListShowsCaptureAccess([untitledOther, titledOwn, dock], ownPID: own))
        XCTAssertFalse(SystemPermissionChecker.windowListShowsCaptureAccess([], ownPID: own))
    }

    func testSystemCheckerStatusDoesNotCrash() {
        // Read-only calls; the result depends on the host, so only assert it is a valid value.
        let checker = SystemPermissionChecker()
        for kind in PermissionKind.allCases {
            let s = checker.status(for: kind)
            XCTAssertTrue([.granted, .denied, .notDetermined].contains(s))
        }
    }
}
