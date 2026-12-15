import Foundation

/// Events published by `VoiceSessionController`.
public enum VoiceEvent: Sendable, Equatable {
    /// Normalized microphone level, 0...1, for the HUD waveform.
    case audioLevel(Float)
    /// Speech onset. The orchestrator treats this as the barge-in trigger.
    case speechStarted
    case speechEnded
    case partialTranscript(text: String, isStable: Bool)
    case finalTranscript(text: String)
    case error(String)
}

/// One transcription update from a `SpeechTranscribing` engine.
public struct TranscriptionChunk: Sendable, Equatable {
    public var text: String
    public var isFinal: Bool
    public init(text: String, isFinal: Bool) {
        self.text = text
        self.isFinal = isFinal
    }
}

public enum VoiceConfirmationIntent: Sendable, Equatable {
    case approve
    case deny
}

public enum VoiceError: Error, Sendable, Equatable, CustomStringConvertible {
    case alreadyActive
    case captureUnavailable(String)
    case transcriberUnavailable(String)
    case transport(String)

    public var description: String {
        switch self {
        case .alreadyActive: return "Voice session already active"
        case .captureUnavailable(let m): return "Audio capture unavailable: \(m)"
        case .transcriberUnavailable(let m): return "Speech transcriber unavailable: \(m)"
        case .transport(let m): return "Transport error: \(m)"
        }
    }
}

/// Maps a spoken reply to an approve/deny intent. Deny is checked first so
/// "don't do it" is a denial.
public enum VoiceConfirmationMatcher {
    private static let denyPhrases = ["don't", "dont", "do not", "no", "nope", "cancel", "stop", "abort", "negative"]
    private static let approvePhrases = ["yes", "yeah", "yep", "confirm", "confirmed", "go ahead", "do it", "approve", "okay", "ok", "proceed"]

    public static func match(_ transcript: String) -> VoiceConfirmationIntent? {
        let normalized = normalize(transcript)
        guard !normalized.isEmpty else { return nil }
        if denyPhrases.contains(where: { containsPhrase(normalized, $0) }) { return .deny }
        if approvePhrases.contains(where: { containsPhrase(normalized, $0) }) { return .approve }
        return nil
    }

    private static func normalize(_ s: String) -> String {
        let lowered = s.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let kept = lowered.map { ($0.isLetter || $0.isNumber || $0 == "'") ? $0 : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    private static func containsPhrase(_ haystack: String, _ phrase: String) -> Bool {
        " \(haystack) ".contains(" \(phrase) ")
    }
}
