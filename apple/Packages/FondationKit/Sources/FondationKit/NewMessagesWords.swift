import Foundation

/// The button of the iPhone and iPad that goes to the end of a chat once messages landed below.
public enum NewMessagesWords {
    /// `beside`: the card of a sub-agent's request is under the button. The count alone keeps to the edge,
    /// off the titles that scroll behind it.
    public static func label(_ count: Int, beside card: Bool) -> String { card ? "\(count)" : spoken(count) }
    /// What VoiceOver says, always whole.
    public static func spoken(_ count: Int) -> String { count == 1 ? "1 new message" : "\(count) new messages" }
}
