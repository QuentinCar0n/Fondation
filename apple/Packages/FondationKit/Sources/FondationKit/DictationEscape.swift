import Foundation

/// What Esc and the cross of the pill do to the dictation in progress (#18). Esc belongs to whatever waits for it: a
/// menu, a sheet, the command palette, the terminal, another window. The take goes only when the composer has the
/// focus and nothing else is open, and a long one only after a question.
public enum DictationEscape: Equatable, Sendable {
    /// The key goes on its way, the take is not touched.
    case pass
    /// The take and its audio are thrown away.
    case discard
    /// "Discard this dictation?"
    case ask

    /// Seconds from which a take is not thrown away without a question.
    public static let longTake: Double = 10

    /// `seconds`: length of the take so far. `composerFocused`: the person writes in the field this take writes to.
    /// `somethingOpen`: anything that closes with Esc is on screen.
    public static func key(_ state: DictationVoiceState, seconds: Double, composerFocused: Bool, somethingOpen: Bool) -> DictationEscape {
        switch state {
        case .preparing, .listening, .paused:
            return composerFocused && !somethingOpen ? cross(seconds: seconds) : .pass
        case .idle, .transcribing: // after the stop, the words are on their way to the draft
            return .pass
        }
    }

    /// The cross is a click on purpose: only the length counts.
    public static func cross(seconds: Double) -> DictationEscape { seconds < longTake ? .discard : .ask }
}
