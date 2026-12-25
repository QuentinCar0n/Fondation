/// The categories of an approval notification, and the buttons of each.
///
/// "Allow" is for the notification this iPhone wrote itself, with the whole request in it. A push from a
/// computer does not hold the request, whatever the version of its Fondation: it offers "Open". Its
/// categories are the ones without "whole", so this app never gives them "Allow".
public enum ApprovalNotificationCategory: String, CaseIterable, Sendable {
    /// Pushed by a Fondation that does not know `open` yet.
    case thread = "fondation.approval"
    case bot = "fondation.approval.bot"
    /// Pushed, or written here for a request that does not fit.
    case open = "fondation.approval.open"
    case whole = "fondation.approval.whole"
    case botWhole = "fondation.approval.botwhole"

    public enum Button: Equatable, Sendable {
        case allow, open, notNow
    }

    public var buttons: [Button] {
        switch self {
        case .thread, .bot, .open: [.open, .notNow]
        case .whole, .botWhole: [.allow, .notNow]
        }
    }

    /// The category of a notification written on this iPhone.
    public static func local(isBot: Bool, isWhole: Bool) -> ApprovalNotificationCategory {
        isWhole ? (isBot ? .botWhole : .whole) : .open
    }
}
