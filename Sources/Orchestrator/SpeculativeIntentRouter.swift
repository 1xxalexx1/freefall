import Foundation

/// Pure-Swift intent router for speculative early execution while the user is speaking
/// and 0ms-LLM direct fast-path execution for pure single-app open/focus commands.
public enum SpeculativeIntentRouter: Sendable {
    /// Tracks apps already speculatively pre-focused during the current voice utterance
    /// so repeated partial transcripts never re-trigger `focus_app` for the same app.
    public struct PrefocusTracker: Sendable {
        private var prefocusedKeys: Set<String> = []

        public init() {}

        /// Returns an app name to speculatively pre-focus if `partialTranscript` contains
        /// a safe leading app-open/focus intent that has not already been pre-focused in
        /// this utterance.
        public mutating func nextAppToPreFocus(from partialTranscript: String) -> String? {
            guard let app = SpeculativeIntentRouter.leadingAppToPreFocus(from: partialTranscript) else {
                return nil
            }
            let key = app.lowercased()
            guard prefocusedKeys.insert(key).inserted else { return nil }
            return app
        }

        /// Resets deduplication state at utterance boundaries (speech start/end/final).
        public mutating func reset() {
            prefocusedKeys.removeAll(keepingCapacity: true)
        }
    }

    // Leading polite / conversational fillers stripped before matching an action verb.
    private static let leadingFillers: [[String]] = [
        ["hey", "freefall"],
        ["can", "you", "please"],
        ["could", "you", "please"],
        ["would", "you", "please"],
        ["i", "want", "you", "to"],
        ["i", "need", "you", "to"],
        ["go", "ahead", "and"],
        ["can", "you"],
        ["could", "you"],
        ["would", "you"],
        ["will", "you"],
        ["freefall"],
        ["hey"],
        ["okay"],
        ["ok"],
        ["please"],
        ["pls"],
        ["um"],
        ["uh"],
        ["so"],
        ["now"],
        ["first"],
        ["just"],
        ["quickly"],
    ]

    // Safe, reversible app launch/focus verbs (longest first).
    private static let actionVerbs: [[String]] = [
        ["switch", "to"],
        ["go", "to"],
        ["bring", "up"],
        ["pull", "up"],
        ["focus", "on"],
        ["jump", "to"],
        ["head", "to"],
        ["open", "up"],
        ["open"],
        ["launch"],
        ["focus"],
        ["activate"],
        ["start"],
    ]

    // Pronouns, articles, and generic non-app nouns that must never be treated as app names.
    private static let rejectedTargets: Set<String> = [
        "it", "this", "that", "these", "those", "them", "they", "him", "her",
        "a", "an", "the", "my", "your", "our", "their", "his", "its",
        "some", "any", "one", "here", "there", "up", "down", "back", "next", "last",
        "new", "all", "me", "us", "you",
        "file", "files", "tab", "tabs", "window", "windows", "page", "pages",
        "link", "links", "url", "site", "website", "menu", "folder", "folders",
        "document", "documents", "doc", "docs", "image", "images", "video", "videos",
        "email", "emails", "message", "messages", "app", "application", "program",
        "something", "anything", "everything", "nothing",
    ]

    // Words that signal a follow-up clause rather than part of an app name.
    private static let clauseStopWords: Set<String> = [
        "and", "then", "to", "for", "in", "on", "at", "with", "from", "into",
        "up", "down", "uh", "um", "like", "please", "pls",
        "search", "find", "go", "click", "type", "create", "make", "draw",
        "write", "check", "show", "tell", "play", "new", "close", "quit",
        "delete", "move", "select", "press", "scroll", "open", "launch",
        "where", "when", "while", "so", "but", "or", "because", "if",
    ]

    // Canonical names for common macOS apps with non-trivial casing or aliases.
    private static let canonicalNames: [String: String] = [
        "vscode": "Visual Studio Code",
        "vs code": "Visual Studio Code",
        "visual studio code": "Visual Studio Code",
        "iterm": "iTerm",
        "iterm2": "iTerm2",
        "whatsapp": "WhatsApp",
        "chatgpt": "ChatGPT",
        "xcode": "Xcode",
        "excalidraw": "Excalidraw",
        "blender": "Blender",
        "safari": "Safari",
        "finder": "Finder",
        "zen": "Zen",
        "figma": "Figma",
        "slack": "Slack",
        "discord": "Discord",
        "spotify": "Spotify",
        "chrome": "Google Chrome",
        "google chrome": "Google Chrome",
        "arc": "Arc",
        "firefox": "Firefox",
        "terminal": "Terminal",
        "notes": "Notes",
        "mail": "Mail",
        "calendar": "Calendar",
        "messages": "Messages",
        "preview": "Preview",
        "music": "Music",
        "photos": "Photos",
        "system settings": "System Settings",
        "activity monitor": "Activity Monitor",
        "final cut pro": "Final Cut Pro",
        "notion": "Notion",
        "obsidian": "Obsidian",
        "linear": "Linear",
        "cursor": "Cursor",
        "ghostty": "Ghostty",
        "warp": "Warp",
        "raycast": "Raycast",
    ]

    private static let maxAppNameWords = 3

    /// Extracts a safe, reversible leading app name to pre-focus while the user is still speaking
    /// (e.g., `"can you go open blender and uh"` -> `"Blender"`).
    /// Returns `nil` for vague pronouns (`"open it"`), URLs/paths, or non-app commands.
    public static func leadingAppToPreFocus(from text: String) -> String? {
        guard let parsed = parseLeadingApp(from: text) else { return nil }
        return parsed.appName
    }

    /// Returns an app name ONLY when the ENTIRE instruction is a pure single-app open/focus command
    /// with no follow-up clause (e.g., `"open Safari"`, `"launch Blender"`, `"switch to Zen"`).
    /// Returns `nil` when there is any follow-up clause (`"open Safari and search..."`).
    public static func directFastPath(for text: String) -> String? {
        guard let parsed = parseLeadingApp(from: text), !parsed.hasFollowUp else {
            return nil
        }
        return parsed.appName
    }

    // MARK: - Parsing

    private struct ParsedIntent {
        let appName: String
        let hasFollowUp: Bool
    }

    private struct RawToken {
        let original: String
        let cleaned: String
        let lower: String
        let hasTrailingClausePunctuation: Bool
    }

    private static func parseLeadingApp(from text: String) -> ParsedIntent? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let tokens = tokenize(trimmed)
        guard tokens.count >= 2 else { return nil }

        // 1. Strip leading conversational fillers.
        var idx = stripFillers(tokens: tokens)
        guard idx < tokens.count else { return nil }

        // Strip standalone "go" when immediately followed by another action verb (e.g. "can you go open blender").
        if tokens[idx].lower == "go", idx + 1 < tokens.count, matchVerb(tokens: tokens, at: idx + 1) != nil {
            idx += 1
        }

        // 2. Match a safe open/launch/focus verb.
        guard let verbLen = matchVerb(tokens: tokens, at: idx) else { return nil }
        idx += verbLen
        guard idx < tokens.count else { return nil }

        // 3. Collect app-name tokens until a clause boundary or punctuation.
        var appTokens: [RawToken] = []
        var sawClauseEnd = false
        var scan = idx

        while scan < tokens.count && appTokens.count < maxAppNameWords {
            let tok = tokens[scan]
            if tok.cleaned.isEmpty {
                scan += 1
                continue
            }
            if isURLOrPath(tok.original) {
                return nil
            }
            if appTokens.isEmpty {
                if rejectedTargets.contains(tok.lower) || clauseStopWords.contains(tok.lower) {
                    return nil
                }
            } else {
                if clauseStopWords.contains(tok.lower) || rejectedTargets.contains(tok.lower) {
                    // Allow trailing "app" / "application" / "please" to be ignored cleanly.
                    if tok.lower == "app" || tok.lower == "application" {
                        scan += 1
                        if tok.hasTrailingClausePunctuation { sawClauseEnd = true }
                        break
                    }
                    break
                }
            }

            appTokens.append(tok)
            scan += 1
            if tok.hasTrailingClausePunctuation {
                sawClauseEnd = true
                break
            }
        }

        guard !appTokens.isEmpty else { return nil }

        // Check whether any meaningful follow-up tokens remain after the app name.
        var remaining = tokens[scan...].filter { !$0.cleaned.isEmpty }
        // Strip optional trailing polite filler ("please", "app", "now") only when no clause punctuation intervened.
        if !sawClauseEnd {
            while let last = remaining.last, ["please", "pls", "app", "application"].contains(last.lower) {
                remaining.removeLast()
            }
        }
        let hasFollowUp = !remaining.isEmpty

        let canonical = canonicalize(appTokens)
        guard canonical.count >= 2 else { return nil }

        return ParsedIntent(appName: canonical, hasFollowUp: hasFollowUp)
    }

    private static func tokenize(_ text: String) -> [RawToken] {
        let clausePunct: Set<Character> = [",", ";", ":", "\n"]
        let trimChars = CharacterSet(charactersIn: ".,!?;:\"'()[]{}")
        return text.split(whereSeparator: \.isWhitespace).map { rawSub in
            let original = String(rawSub)
            let hasClausePunct = original.last.map { clausePunct.contains($0) } ?? false
            let cleaned = original.trimmingCharacters(in: trimChars)
            return RawToken(
                original: original,
                cleaned: cleaned,
                lower: cleaned.lowercased(),
                hasTrailingClausePunctuation: hasClausePunct
            )
        }
    }

    private static func stripFillers(tokens: [RawToken]) -> Int {
        var idx = 0
        var matched = true
        while matched && idx < tokens.count {
            matched = false
            for filler in leadingFillers {
                if matches(sequence: filler, in: tokens, at: idx) {
                    idx += filler.count
                    matched = true
                    break
                }
            }
        }
        return idx
    }

    private static func matchVerb(tokens: [RawToken], at idx: Int) -> Int? {
        for verb in actionVerbs {
            if matches(sequence: verb, in: tokens, at: idx) {
                return verb.count
            }
        }
        return nil
    }

    private static func matches(sequence: [String], in tokens: [RawToken], at idx: Int) -> Bool {
        guard idx + sequence.count <= tokens.count else { return false }
        for (offset, word) in sequence.enumerated() {
            if tokens[idx + offset].lower != word { return false }
        }
        return true
    }

    private static func isURLOrPath(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower.contains("://") || lower.hasPrefix("/") || lower.hasPrefix("~/") {
            return true
        }
        let domainSuffixes = [".com", ".org", ".net", ".io", ".dev", ".app", ".ai", ".co", ".edu", ".gov"]
        let stripped = lower.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"'()"))
        return domainSuffixes.contains { stripped.hasSuffix($0) && stripped.count > $0.count }
    }

    private static func canonicalize(_ tokens: [RawToken]) -> String {
        let joinedLower = tokens.map(\.lower).joined(separator: " ")
        if let known = canonicalNames[joinedLower] {
            return known
        }
        return tokens.map { tok in
            let s = tok.cleaned
            // Preserve intentional mixed/upper casing (e.g., "iTerm", "VSCode", "ChatGPT").
            if s.contains(where: \.isUppercase) {
                return s
            }
            guard let first = s.first else { return s }
            return first.uppercased() + s.dropFirst()
        }.joined(separator: " ")
    }
}
