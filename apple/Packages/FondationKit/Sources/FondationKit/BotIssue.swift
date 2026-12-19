import Foundation

/// What keeps a bot from working, as the apps show it: a short title, one calm line, and the
/// steps to fix it. Built from the bot's status and its `Blocked` reason (the daemon writes the
/// helper's `permission_missing` message there, e.g. "screen recording permission missing").
/// The daemon lifts a permission block on its own once the permission is granted.
public struct BotIssue: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A macOS privacy permission Fondation Computer Helper does not have.
        case permission(BotPermission)
        /// The global stop: no bot acts until the user resumes them.
        case allStopped
        /// Any other block, shown with the daemon's own words as detail.
        case other
    }

    public let kind: Kind
    public let title: String
    public let message: String
    /// The daemon's text, kept for a "Details" line; nil when the title already says it.
    public let detail: String?
    /// SF Symbol for the issue.
    public let symbol: String

    /// The issue to show for a bot, or nil when nothing blocks it.
    public static func of(status: BotStatus, reason: String?, allStopped: Bool) -> BotIssue? {
        if allStopped {
            return BotIssue(
                kind: .allStopped, title: "All bots are stopped",
                message: "None of them acts until you resume them.",
                detail: nil, symbol: "pause.circle.fill")
        }
        guard status == .blocked else { return nil }
        let text = (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let permission = BotPermission(reason: text) {
            return BotIssue(
                kind: .permission(permission), title: "\(permission.title) is off",
                message: permission.why, detail: nil, symbol: permission.symbol)
        }
        return BotIssue(
            kind: .other, title: "Needs your attention",
            message: "The bot stopped before finishing and is waiting for you.",
            detail: text.isEmpty ? nil : text, symbol: "hand.raised.fill")
    }
}

/// A macOS privacy permission the bots need, with where it lives in System Settings.
public enum BotPermission: String, CaseIterable, Sendable {
    case screenRecording, accessibility, inputMonitoring

    /// Reads the daemon's `Blocked` reason ("accessibility permission missing", "Screen Recording
    /// permission is not allowed", ...). Nil when the reason names no known permission.
    public init?(reason: String) {
        let r = reason.lowercased()
        guard r.contains("permission") || r.contains("not allowed") else { return nil }
        if r.contains("screen recording") || r.contains("screen capture") {
            self = .screenRecording
        } else if r.contains("input monitoring") {
            self = .inputMonitoring
        } else if r.contains("accessibility") {
            self = .accessibility
        } else {
            return nil
        }
    }

    /// The pane's name in System Settings, Privacy & Security.
    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        }
    }

    /// One line on what the bot cannot do without it.
    public var why: String {
        switch self {
        case .screenRecording: "Your bot can't see the Mac's screen yet."
        case .accessibility: "Your bot can't click or type on the Mac yet."
        case .inputMonitoring: "Your bot can't tell when you take over the Mac yet."
        }
    }

    public var symbol: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility: "cursorarrow.click.2"
        case .inputMonitoring: "keyboard"
        }
    }

    /// The path to the switch, for breadcrumb chips.
    public var settingsPath: [String] { ["System Settings", "Privacy & Security", title] }

    /// Opens the pane directly on the Mac.
    public var settingsURL: URL? {
        let pane = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    /// The app to turn on in the pane.
    public static let helperName = "Fondation Computer Helper"
}
