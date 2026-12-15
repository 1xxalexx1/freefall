import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Speech

public enum PermissionKind: String, Sendable, CaseIterable, Equatable {
    case accessibility, screenRecording, microphone, speechRecognition

    /// Deep link into System Settings > Privacy & Security.
    public var settingsURL: URL {
        let anchor: String
        switch self {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .speechRecognition: anchor = "Privacy_SpeechRecognition"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

public enum PermissionStatus: String, Sendable, Equatable {
    case granted, denied, notDetermined
}

public protocol PermissionProviding: Sendable {
    func status(for kind: PermissionKind) -> PermissionStatus
    /// Triggers the system prompt / request flow and returns the status afterwards (which may still be
    /// pending for Accessibility and Screen Recording, where macOS needs a manual toggle).
    func request(_ kind: PermissionKind) async -> PermissionStatus
}

public extension PermissionProviding {
    func allStatuses() -> [PermissionKind: PermissionStatus] {
        Dictionary(uniqueKeysWithValues: PermissionKind.allCases.map { ($0, status(for: $0)) })
    }
}

/// Real checks. Accessibility and Screen Recording only expose a Bool, so "not granted" is reported
/// as `.denied`; the Microphone and Speech Recognition APIs distinguish `.notDetermined`.
public struct SystemPermissionChecker: PermissionProviding {
    public init() {}

    public func status(for kind: PermissionKind) -> PermissionStatus {
        switch kind {
        case .accessibility:
            return AXIsProcessTrusted() ? .granted : .denied
        case .screenRecording:
            // CGPreflightScreenCaptureAccess() is cached per process and often stays false after the user grants
            // access, which used to trigger a false "restart to grant" loop. Fall back to a live probe.
            if CGPreflightScreenCaptureAccess() { return .granted }
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            return Self.windowListShowsCaptureAccess(windows, ownPID: getpid()) ? .granted : .denied
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        case .speechRecognition:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        }
    }

    /// Without Screen Recording access, `CGWindowListCopyWindowInfo` omits `kCGWindowName` for other processes'
    /// windows. A titled window owned by another (non-Dock) process therefore proves access is live.
    public static func windowListShowsCaptureAccess(_ windows: [[String: Any]], ownPID: Int32) -> Bool {
        windows.contains { w in
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != ownPID,
                  let name = w[kCGWindowName as String] as? String, !name.isEmpty else { return false }
            return (w[kCGWindowOwnerName as String] as? String) != "Dock"
        }
    }

    public func request(_ kind: PermissionKind) async -> PermissionStatus {
        switch kind {
        case .accessibility:
            // Literal value of kAXTrustedCheckOptionPrompt (the C global is not concurrency-safe in Swift 6).
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options) ? .granted : .denied
        case .screenRecording:
            if status(for: .screenRecording) == .granted { return .granted }
            return CGRequestScreenCaptureAccess() ? .granted : .denied
        case .microphone:
            return await AVCaptureDevice.requestAccess(for: .audio) ? .granted : .denied
        case .speechRecognition:
            let result: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
            }
            switch result {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        }
    }
}
