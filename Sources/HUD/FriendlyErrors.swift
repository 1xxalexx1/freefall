import Foundation

/// Translates technical backend, transport, and OS errors into calm, plain-English messages
/// while leaving callers free to log the full raw error in the Transcript.
public enum FriendlyErrors {
    public static func format(_ raw: String) -> (headline: String, detail: String) {
        let lower = raw.lowercased()

        if lower.contains("missingapikey")
            || lower.contains("missing api key")
            || lower.contains("no api key")
            || lower.contains("invalid_api_key")
            || lower.contains("unauthorized")
            || lower.contains("status 401")
            || lower.contains("http 401")
        {
            return (
                headline: "API key needed",
                detail: "Add your API key in Settings, or switch to Claude, Antigravity, or Local AI."
            )
        }

        if lower.contains("claude executable not found")
            || lower.contains("claude: command not found")
            || (lower.contains("claude") && lower.contains("not found"))
        {
            return (
                headline: "Claude CLI not found",
                detail: "Install Claude Code or choose another model from the bottom-left menu."
            )
        }

        if lower.contains("agy executable not found")
            || lower.contains("agy: command not found")
            || (lower.contains("agy") && lower.contains("not found"))
        {
            return (
                headline: "Antigravity CLI not found",
                detail: "Install the Antigravity CLI or choose another model from the bottom-left menu."
            )
        }

        if lower.contains("rate_limit")
            || lower.contains("rate limit")
            || lower.contains("too many requests")
            || lower.contains("429")
            || lower.contains("quota exceeded")
        {
            return (
                headline: "Model is temporarily busy",
                detail: "You hit a rate limit. Wait a moment and try again, or switch to another model."
            )
        }

        if lower.contains("accessibility")
            || lower.contains("input monitoring")
            || lower.contains("not trusted")
            || lower.contains("axerror")
        {
            return (
                headline: "Accessibility permission needed",
                detail: "Turn on Accessibility for Freefall in System Settings so it can see and click on screen."
            )
        }

        if lower.contains("freefall hud is frontmost") || lower.contains("hud is frontmost") {
            return (
                headline: "Click the app you want to control",
                detail: "Freefall was focused instead of your target app. Click the app first, then try again."
            )
        }

        if lower.contains("backenderror.transport")
            || lower.contains("transport")
            || lower.contains("connection refused")
            || lower.contains("could not connect")
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("offline")
        {
            return (
                headline: "Couldn't reach the model",
                detail: "Check your internet connection or local model server, then try again."
            )
        }

        return (
            headline: "Something went wrong",
            detail: "Freefall couldn't finish that step. Open Transcript for technical details."
        )
    }
}
