import Foundation

/// Errors surfaced by the perception layer. Never carries pixel or AX payloads.
public enum PerceptionError: Error, Sendable, Equatable {
    case accessibilityNotTrusted
    case noFrontmostApp
    case noWindow
    case screenRecordingDenied
    case captureFailed(String)
    case encodingFailed(String)
    case ocrFailed(String)
    case invalidBuffer
}
