import Foundation

/// Parsed intent of a spoken or typed response to a confirmation prompt.
public enum ConfirmationDecision: String, Sendable, Equatable {
    case approve
    case deny
    case none
}

/// Recognizes approval and denial phrases for the confirmation gate.
/// Deny phrases are checked first, so "don't do it" is a denial, not an approval.
public enum ConfirmationPhrase: Sendable {
    public static let approvePhrases = [
        "yes", "yeah", "yep", "confirm", "approve", "go ahead", "do it", "ok", "okay", "sure", "proceed",
    ]
    public static let denyPhrases = [
        "no", "nope", "cancel", "stop", "deny", "don't", "dont", "do not", "abort",
    ]

    public static func parse(_ phrase: String) -> ConfirmationDecision {
        let text = phrase.lowercased()
        for deny in denyPhrases where matches(deny, in: text) {
            return .deny
        }
        for approve in approvePhrases where matches(approve, in: text) {
            return .approve
        }
        return .none
    }

    /// Whole-phrase, case-insensitive match with non-alphanumeric boundaries
    /// (apostrophes belong to the phrase, e.g. "don't").
    static func matches(_ phrase: String, in text: String) -> Bool {
        let pattern = "(^|[^a-z0-9])" + NSRegularExpression.escapedPattern(for: phrase) + "([^a-z0-9]|$)"
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}
