import Foundation

// What the composer may send (nightly E2E 2026-12-19, explore P4): only text the user committed
// and can see. The system can hold text in the field that the user never accepted: an inline
// prediction in grey, or an input method composition that is still marked. Sending it once made
// the agent run a phantom "The " from a composer that looked empty.

public enum ComposerSendText {
    /// Settings of the system text input on the message composer. Inline predictions and automatic
    /// completion put words in the field that the user did not type; in a composer whose text an
    /// agent executes, that is never wanted. Spelling checks and autocorrection stay: what they
    /// change is visible in the field before it is sent.
    public struct InputPolicy: Equatable, Sendable {
        public let inlinePredictions: Bool
        public let automaticTextCompletion: Bool
        public let continuousSpellChecking: Bool
        public let automaticSpellingCorrection: Bool
    }

    public static let composerPolicy = InputPolicy(
        inlinePredictions: false,
        automaticTextCompletion: false,
        continuousSpellChecking: true,
        automaticSpellingCorrection: true
    )

    /// The text that was committed: `text` without its marked range (uncommitted prediction or
    /// composition). An invalid range leaves the text as it is.
    public static func committed(_ text: String, markedRange: NSRange?) -> String {
        guard let r = markedRange, r.location != NSNotFound, r.length > 0,
              let range = Range(r, in: text) else { return text }
        var out = text
        out.removeSubrange(range)
        return out
    }

    /// True when the text holds something to send: an empty or whitespace-only field sends nothing.
    public static func hasContent(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
