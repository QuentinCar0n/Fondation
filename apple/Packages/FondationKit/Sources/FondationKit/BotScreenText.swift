import Foundation

// [bots] Words of a bot's Screen surface, the same on the Mac, iPhone and iPad (design review
// BOT-11): the freshness chip over the capture and the line under it that says who drives the screen.

/// Freshness chip drawn at the top left of a bot's latest capture.
public enum BotScreenFreshness: Equatable, Sendable {
    /// Captured less than `liveSeconds` ago (green dot).
    case live
    /// Older capture: "12 s ago", "3 min ago", "1 h ago" (gray).
    case ago(String)
    /// The bot is paused: the capture does not move.
    case paused

    /// A capture younger than this reads "Live".
    public static let liveSeconds: TimeInterval = 5

    public static func of(capturedAt: Date, paused: Bool, now: Date) -> BotScreenFreshness {
        if paused { return .paused }
        let age = max(0, now.timeIntervalSince(capturedAt))
        if age < liveSeconds { return .live }
        let s = Int(age)
        if s < 60 { return .ago("\(s) s ago") }
        if s < 3600 { return .ago("\(s / 60) min ago") }
        return .ago("\(s / 3600) h ago")
    }

    public var label: String {
        switch self {
        case .live: "Live"
        case .ago(let t): t
        case .paused: "Paused"
        }
    }
}

/// The line under the capture: who uses the screen. One bot drives it at a time (screen lease).
public enum BotScreenHolderText {
    /// "Ops is using the screen", "Waiting for the screen (Scout has it)", or "No bot is using the screen".
    /// `holderName` is the name of the bot holding the lease when it is another bot.
    public static func line(botName: String, botId: String, holderId: String?, holderName: String?) -> String {
        guard let holderId else { return "No bot is using the screen" }
        if holderId == botId { return "\(botName) is using the screen" }
        return "Waiting for the screen (\(holderName ?? "another bot") has it)"
    }
}
