import Foundation

// [bots] Words of a bot's day (docs/design/2026-12-19-bots-review.md, Wave 2): a clean title for
// each thing done (never the raw slash command), a source that means something (Scheduled, You,
// the channel, On its own) or none, and the pace of the day against the bot's usual one. Pure and
// tested, shared by the Mac and iOS Today tabs.

public enum BotDayText {
    /// "/echo Shipped the release notes" reads "Shipped the release notes"; a bare "/summarize"
    /// reads "Summarize"; plain text keeps its first line. Never empty.
    public static func title(_ raw: String) -> String {
        let line = raw.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard line.hasPrefix("/") else { return line.isEmpty ? "Turn" : line }
        let parts = line.dropFirst().split(separator: " ", maxSplits: 1)
        if parts.count == 2 {
            let rest = parts[1].trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { return rest.prefix(1).uppercased() + rest.dropFirst() }
        }
        let command = parts.first.map(String.init) ?? ""
        guard !command.isEmpty else { return "Turn" }
        let words = command.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// Where a thing done came from, in words: "Scheduled", "You", "Telegram", "On its own".
    /// Nil when the source says nothing worth reading.
    public static func source(_ source: String?, kind: String) -> String? {
        if kind == "proactive" { return "On its own" }
        if kind == "briefing" { return nil }
        switch source?.lowercased() {
        case "app", "user", "chat": return "You"
        case "schedule", "scheduled", "cron": return "Scheduled"
        case "heartbeat": return "On its own"
        case "bot": return "Another bot"
        case "webhook": return "Webhook"
        case "telegram": return "Telegram"
        case "imessage": return "iMessage"
        case "slack": return "Slack"
        case "discord": return "Discord"
        case "email", "mail": return "Mail"
        default: return nil
        }
    }

    /// How the day compares to the usual one.
    public enum Pace: Equatable, Sendable {
        /// Nothing done and nothing to do.
        case quiet
        /// Done more than 25 % above the usual day.
        case busier
        /// At least the usual day's work.
        case usual
        /// Under half of the usual day so far.
        case quieter
        /// On the way to the usual day.
        case onPace
        /// No usual yet: everything asked today is done.
        case allDone
        /// No usual yet: things still to do.
        case toDo(Int)
    }

    /// The pace of a day from what got done, what is still to do and the usual day (nil when the
    /// bot has no usual yet).
    public static func pace(done: Int, toDo: Int, usual: Double?) -> Pace {
        if let usual, usual > 0 {
            if done == 0 && toDo == 0 { return .quiet }
            let d = Double(done)
            if d > usual * 1.25 { return .busier }
            if d >= usual { return .usual }
            return d < usual * 0.5 ? .quieter : .onPace
        }
        if toDo > 0 { return .toDo(toDo) }
        return done > 0 ? .allDone : .quiet
    }

    /// The headline of the hero card.
    public static func sentence(_ pace: Pace) -> String {
        switch pace {
        case .quiet: "Quiet day so far"
        case .busier: "Busier than usual"
        case .usual: "A usual day's work, done"
        case .quieter: "Quieter than usual so far"
        case .onPace: "On its usual pace"
        case .allDone: "Everything asked today is done"
        case .toDo(let n): n == 1 ? "1 thing still to do" : "\(n) things still to do"
        }
    }

    /// The usual day: the mean of the past days, once at least 3 of them had work. Nil before.
    public static func usual(_ history: [Int]) -> Double? {
        guard history.filter({ $0 > 0 }).count >= 3 else { return nil }
        return Double(history.reduce(0, +)) / Double(history.count)
    }

    /// "4", "4.5": a usual count, rounded to a half.
    public static func usualText(_ v: Double) -> String {
        let r = (v * 2).rounded() / 2
        return r == r.rounded() ? "\(Int(r))" : String(format: "%.1f", r)
    }
}

/// Words of a journal row (Wave 2): an action in plain words, never a raw tool id, and the app by
/// its name, never its bundle id.
public enum BotJournalText {
    /// "read_window" reads "Read window", "app_list" reads "List apps".
    public static func action(_ tool: String) -> String {
        let known: [String: String] = [
            "app_list": "List apps", "open_app": "Open app", "type_text": "Type text", "read_window": "Read window",
            "screenshot": "Take a screenshot", "click": "Click", "double_click": "Double-click", "right_click": "Right-click",
            "scroll": "Scroll", "drag": "Drag", "key": "Press keys", "keys": "Press keys", "wait": "Wait",
        ]
        if let k = known[tool] { return k }
        let words = tool.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// The symbol of an action, for the row's tile when it has no screenshot.
    public static func symbol(_ tool: String) -> String {
        switch tool {
        case "click", "double_click", "right_click": "cursorarrow.click"
        case "type_text", "key", "keys": "keyboard"
        case "screenshot": "camera.viewfinder"
        case "read_window": "text.viewfinder"
        case "open_app", "app_list": "square.grid.2x2"
        case "scroll": "arrow.up.and.down"
        case "drag": "hand.draw"
        default: "bolt"
        }
    }

    /// The time of an action: hours and minutes today, the day before.
    public static func time(_ ms: Int64, now: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        return Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}
