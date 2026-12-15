import Foundation

public enum ControlError: Error, Sendable, Equatable, LocalizedError {
    /// The CGEventTap could not be created, almost always a missing Accessibility / Input Monitoring grant.
    case eventTapUnavailable
    case hotkeyRegistrationFailed(status: Int32)

    public var errorDescription: String? {
        switch self {
        case .eventTapUnavailable:
            return "Could not create the input event tap. Grant Freefall Accessibility (and Input Monitoring) access in System Settings > Privacy & Security, then try again."
        case .hotkeyRegistrationFailed(let status):
            return "Could not register the global hotkey (OSStatus \(status)). It may already be taken by another app."
        }
    }
}
