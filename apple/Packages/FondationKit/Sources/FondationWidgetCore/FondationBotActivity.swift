import Foundation

// Live Activity of a bot at work on the Mac, and the text of its notifications on the iPhone.
// Started and updated by the app (MobileBotActivity) from the bot events it already receives,
// never by push. Shared by the app (start, update, end, notifications) and the widget extension
// (UI). Privacy: an action line holds the tool and the short app name only, never typed text or
// a field value (the signature takes nothing else).

/// Text of a bot state, the same on the Lock Screen, in the Dynamic Island and in notifications.
public enum FondationBotText {
    /// Daemon bot status (`crates/fondation-bots/src/model.rs`), unknown ones in plain words.
    public static func headline(_ status: String) -> String {
        switch status {
        case "idle": "Idle"
        case "working": "Working"
        case "waiting_approval": "Needs your OK"
        case "paused": "Paused"
        case "blocked": "Blocked"
        case "stopped": "Stopped"
        default: humanized(status) ?? "Unknown"
        }
    }

    /// `type · TextEdit`: the tool, then the short name of the app (last part of a bundle id).
    public static func actionLine(tool: String, app: String?) -> String {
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
        guard !title.isEmpty else { return "Waiting for your approval" }
        guard let r = title.range(of: " in ") else { return title }
        let tool = String(title[..<r.lowerBound])
        let app = String(title[r.upperBound...])
        if app.contains(" ") { return "\(tool) in \(app)" } // "an unknown app"
        return "\(tool) in \(shortApp(app) ?? app)"
    }

    public static let reportLimit = 140

    /// Body of a finished-turn notification: the first line of the bot's report, clipped.
    public static func reportBody(_ report: String?) -> String {
        let line = (report ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#>*-"))) }
            .first { !$0.isEmpty }
        guard let line else { return "Finished" }
        guard line.count > reportLimit else { return line }
        return String(line.prefix(reportLimit - 1)) + "\u{2026}"
    }

    // MARK: Helpers

    static func shortApp(_ app: String?) -> String? {
        let a = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return nil }
        guard !a.contains(" "), let last = a.split(separator: ".").last, !last.isEmpty else { return a }
        return String(last)
    }

    static func humanized(_ raw: String) -> String? {
        let words = raw.split(separator: "_").joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard let first = words.first else { return nil }
        return first.uppercased() + words.dropFirst().lowercased()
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

/// The Live Activity Stop button stops every bot (global stop). Wired by the app at launch; nil in
/// the widget extension.
public enum FondationBotBridge {
    @MainActor public static var stopAll: (() async -> Void)?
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
