import Foundation

// Live Activity of a bot at work on the Mac, and the text of its notifications on the iPhone.
// Started and updated by the app (MobileBotActivity) from the bot events it already receives,
// never by push. Shared by the app (start, update, end, notifications) and the widget extension
// (UI). Privacy: an action line holds the tool and the short app name only, never typed text or
// a field value (the signature takes nothing else). Both come from the model, so possibly from a
// webhook: they are shown only when they look like a name, otherwise as "a tool" / "an app".

/// Text of a bot state, the same on the Lock Screen, in the Dynamic Island and in notifications.
public enum FondationBotText {
    /// Daemon bot status (`crates/fondation-bots/src/model.rs`), unknown ones in plain words.
    public static func headline(_ status: String) -> String {
        switch status {
        case "idle": "Idle"
        case "working": "Working"
        case "waiting_approval": "Needs your OK"
        case "paused": "Paused"
        case "blocked": "Needs attention"
        case "stopped": "Stopped"
        default: humanized(status) ?? "Unknown"
        }
    }

    /// `type · TextEdit`: the tool, then the short name of the app (last part of a bundle id).
    public static func actionLine(tool: String, app: String?) -> String {
        let tool = safeTool(tool)
        guard let app = shortApp(app) else { return tool }
        return "\(tool) \u{00B7} \(app)"
    }

    /// Statuses that keep the Live Activity open. It starts on `working` and ends on any other.
    public static func isLive(_ status: String) -> Bool {
        ["working", "waiting_approval", "paused"].contains(status)
    }

    public static func symbol(_ status: String) -> String {
        switch status {
        case "waiting_approval": "hand.raised"
        case "paused": "pause.circle"
        case "blocked": "exclamationmark.octagon"
        case "stopped": "stop.circle"
        case "idle": "checkmark.circle"
        default: "cursorarrow.motionlines"
        }
    }

    // MARK: Notifications

    public static func approvalTitle(botName: String) -> String {
        let name = botName.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(name.isEmpty ? "Your bot" : name) needs your OK"
    }

    /// Body of a bot card notification from the card title the daemon writes, `<tool> in <app>`
    /// (the app is a bundle id). The card detail is never read here.
    public static func approvalBody(cardTitle: String?) -> String {
        let title = (cardTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = title.range(of: " in ") else { return "Waiting for your approval" }
        let tool = safeTool(String(title[..<r.lowerBound]))
        let app = String(title[r.upperBound...])
        if app == unknownApp { return "\(tool) in \(unknownApp)" }
        return "\(tool) in \(shortApp(app) ?? genericApp)"
    }

    /// Body of a finished-turn notification: the report's first line only when the app could
    /// tell it is the report of a turn the user typed (FondationBotNotice.reportLine).
    public static func finishedBody(botName: String, report: String?) -> String {
        if let report, !report.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return reportBody(report) }
        let name = botName.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(name.isEmpty ? "Your bot" : name) finished a turn"
    }

    public static let reportLimit = 140

    /// Body of a finished-turn notification: the first line of the bot's report, clipped.
    public static func reportBody(_ report: String?) -> String {
        let line = stripped(report ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#>*-"))) }
            .first { !$0.isEmpty }
        guard let line else { return "Finished" }
        guard line.count > reportLimit else { return line }
        return String(line.prefix(reportLimit - 1)) + "\u{2026}"
    }

    // MARK: Helpers

    static let unknownApp = "an unknown app"
    static let genericApp = "an app"
    static let genericTool = "a tool"

    /// The short app name ("TextEdit" from a bundle id, "Final Cut Pro" as is), "an app" when it
    /// does not look like a name, nil when there is none.
    static func shortApp(_ app: String?) -> String? {
        let a = stripped(app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return nil }
        let short = a.contains(" ") ? a : (a.split(separator: ".").last.map(String.init) ?? a)
        return safeName(short) ?? genericApp
    }

    static func safeTool(_ tool: String) -> String {
        safeName(stripped(tool).trimmingCharacters(in: .whitespacesAndNewlines)) ?? genericTool
    }

    /// `[A-Za-z0-9._ -]{1,40}`, or nil.
    static func safeName(_ s: String) -> String? {
        guard (1...40).contains(s.count), s.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return s
    }

    private static let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._ -")

    /// Without control and format characters (bidi overrides, zero-width), newlines kept.
    static func stripped(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { u in
            if u == "\n" { return true }
            switch u.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }))
    }

    static func humanized(_ raw: String) -> String? {
        let words = raw.split(separator: "_").joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard let first = words.first else { return nil }
        return first.uppercased() + words.dropFirst().lowercased()
    }
}

/// One line of a bot's home thread, as the finished-turn notification reads it.
public struct FondationBotTimelineItem: Equatable, Sendable {
    public var runId: String
    public var type: String
    public var text: String?
    /// A `user_message` with no sender: typed by the user (not a schedule, webhook or agent).
    public var fromUser: Bool

    public init(runId: String, type: String, text: String?, fromUser: Bool) {
        self.runId = runId
        self.type = type
        self.text = text
        self.fromUser = fromUser
    }
}

/// Decisions behind the bot notifications, kept pure for tests.
public enum FondationBotNotice {
    private static let cardPrefix = "card:"

    /// The notice occurrence of a card in a bot's home thread: it carries the card id to the
    /// notification, so Approve / Deny answer that card and no other.
    public static func cardOccurrence(_ requestId: String) -> String { cardPrefix + requestId }

    /// The card a notice was posted for, nil for any other notice.
    public static func cardRequestId(occurrence: String?) -> String? {
        guard let o = occurrence, o.hasPrefix(cardPrefix) else { return nil }
        let id = String(o.dropFirst(cardPrefix.count))
        return id.isEmpty ? nil : id
    }

    /// The card an Approve / Deny tap answers: the notified one while it is still open, else none.
    public static func cardToAnswer(notified: String?, open: [String]) -> String? {
        guard let notified, open.contains(notified) else { return nil }
        return notified
    }

    /// The report of run `runId`: its last assistant message, only when the user typed the
    /// message that started it. Any doubt (schedule, webhook, no message in that run) is nil.
    public static func reportLine(_ items: [FondationBotTimelineItem], runId: String?) -> String? {
        guard let runId, !runId.isEmpty else { return nil }
        let run = items.filter { $0.runId == runId }
        guard let first = run.first(where: { $0.type == "user_message" }), first.fromUser else { return nil }
        return run.last { $0.type == "assistant_message" }?.text
    }
}

/// Keeps Live Activity updates a few seconds apart, within the iOS update budget.
public struct FondationBotThrottle: Sendable {
    public let interval: TimeInterval
    private var last: Date?

    public init(interval: TimeInterval = 3) { self.interval = interval }

    /// True when an update may go out now (and records it).
    public mutating func allow(_ now: Date) -> Bool {
        if let last, now.timeIntervalSince(last) < interval { return false }
        last = now
        return true
    }

    public mutating func reset() { last = nil }
}

/// The Live Activity Stop button stops every bot (global stop). Wired by the app in its `init`,
/// before any intent runs; nil in the widget extension. Throws when the Mac could not be reached.
public enum FondationBotBridge {
    @MainActor public static var stopAll: (() async throws -> Void)?
}

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

public struct FondationBotAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// Daemon bot status: working | waiting_approval | paused | idle | stopped | blocked.
        public var status: String
        /// `FondationBotText.actionLine`: tool and short app name only.
        public var action: String
        public var updatedAt: Date

        public init(status: String, action: String, updatedAt: Date = .now) {
            self.status = status
            self.action = action
            self.updatedAt = updatedAt
        }
    }

    public let botId: String
    public let botName: String

    public init(botId: String, botName: String) {
        self.botId = botId
        self.botName = botName
    }
}
#endif
