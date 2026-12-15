import Foundation

/// Marks a partial transcript stable once its text has been unchanged for
/// `stabilityWindowMs`, and it has at least `minWords` words or ends with
/// sentence punctuation. Timestamps are in seconds from any monotonic clock.
public struct PartialTranscriptStabilizer: Sendable {
    public var stabilityWindowMs: Double
    public var minWords: Int

    private var lastText = ""
    private var changedAt: Double = 0

    public init(stabilityWindowMs: Double = 350, minWords: Int = 3) {
        self.stabilityWindowMs = stabilityWindowMs
        self.minWords = minWords
    }

    public mutating func reset() {
        lastText = ""
        changedAt = 0
    }

    public mutating func update(text: String, at timestamp: Double) -> (text: String, isStable: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != lastText {
            lastText = trimmed
            changedAt = timestamp
            return (text, false)
        }
        guard !trimmed.isEmpty, qualifies(trimmed) else { return (text, false) }
        let elapsedMs = (timestamp - changedAt) * 1000
        return (text, elapsedMs + 1e-9 >= stabilityWindowMs)
    }

    private func qualifies(_ s: String) -> Bool {
        let words = s.split(whereSeparator: { $0.isWhitespace }).count
        if words >= minWords { return true }
        guard let last = s.last else { return false }
        return ".!?".contains(last)
    }
}
