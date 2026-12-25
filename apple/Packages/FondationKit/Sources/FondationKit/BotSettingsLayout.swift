import Foundation
import Observation

// [bots] Settings of a bot, the same on Mac and iOS (design review BOT-2): named sections instead
// of a "More" drawer, every row with a value on its right, and Pause or Resume in the page header.
// The apps map each item to their own page; the texts and the order live here.

/// One row of a bot's settings.
public enum BotSettingsItem: String, CaseIterable, Sendable {
    case autonomy, canUse, limits
    case checksIn, schedules
    case engine, persona, memory
    case channels, team, workspace

    public var title: String {
        switch self {
        case .autonomy: "Permissions"
        case .canUse: "Can use"
        case .limits: "Limits"
        case .checksIn: "Checks in"
        case .schedules: "Scheduled tasks"
        case .engine: "Engine"
        case .persona: "Persona"
        case .memory: "Memory"
        case .channels: "Channels"
        case .team: "Team"
        case .workspace: "Workspace"
        }
    }
}

/// A titled group of rows.
public struct BotSettingsSection: Identifiable, Sendable {
    public let title: String
    public let items: [BotSettingsItem]
    /// One plain line under the group: what the rows have in common.
    public var footer: String? = nil
    public var id: String { title }
}

public enum BotSettingsLayout {
    /// The sections of a bot's settings, in order. Stop all bots and Delete bot follow them.
    public static let sections: [BotSettingsSection] = [
        BotSettingsSection(title: "What it can do", items: [.autonomy, .canUse, .limits],
                           footer: "How far it goes before it asks you, and when it stops."),
        BotSettingsSection(title: "When it speaks first", items: [.checksIn, .schedules],
                           footer: "What it starts on its own, without a message from you."),
        BotSettingsSection(title: "Who it is", items: [.engine, .persona, .memory],
                           footer: "The model it runs on, how it talks and what it remembers."),
        BotSettingsSection(title: "Where it lives", items: [.channels, .team, .workspace],
                           footer: "Where you can reach it, who it works with and where it acts."),
    ]
}

/// The gray value at the right of each row. Nil while the value is still loading.
public enum BotSettingsSummary {
    /// The mode as what the bot does.
    public static func autonomy(_ mode: BotMode) -> String {
        switch mode {
        case .supervised: "Ask before every action"
        case .auto: "Ask outside allowed apps"
        case .fullAccess: "Acts on its own"
        case .unknown: mode.title
        }
    }

    /// "30 min · 300 actions".
    public static func limits(_ l: BotLimitsDTO) -> String {
        "\(duration(l.maxTurnSecs)) · \(l.maxActionsPerTurn == 1 ? "1 action" : "\(l.maxActionsPerTurn) actions")"
    }

    /// "45 s", "30 min", "1 h", "1 h 30 min".
    public static func duration(_ secs: Int) -> String {
        if secs < 60 { return "\(max(secs, 0)) s" }
        let minutes = secs / 60
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60, m = minutes % 60
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }

    /// "None", "1", "2".
    public static func schedules(_ count: Int?) -> String? {
        guard let count else { return nil }
        return count == 0 ? "None" : "\(count)"
    }

    /// The first line of the persona, or "Default" when it is empty.
    public static func persona(_ persona: String) -> String {
        let line = persona.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        if line.isEmpty { return "Default" }
        return line.count > 28 ? String(line.prefix(27)) + "…" : line
    }

    public static let memory = "MEMORY.md · USER.md"

    /// "Telegram · iMessage", "Telegram" or "Off". Nil while loading or when unread.
    public static func channels(_ c: BotChannelsDTO?) -> String? {
        guard let c else { return nil }
        var on: [String] = []
        if c.telegram?.enabled == true { on.append("Telegram") }
        if c.imessage?.enabled == true { on.append("iMessage") }
        return on.isEmpty ? "Off" : on.joined(separator: " · ")
    }

    /// "Alone", "1 bot", "2 bots": the bots this one may message.
    public static func team(_ reachable: Int?) -> String? {
        guard let reachable else { return nil }
        switch reachable {
        case 0: return "Alone"
        case 1: return "1 bot"
        default: return "\(reachable) bots"
        }
    }

    public static func workspace(_ w: BotWorkspaceDTO) -> String {
        w.kind == "vm" ? "Virtual Mac" : "This Mac"
    }
}

/// The one control of a bot's page header: Pause while it can work, Resume once paused or stopped,
/// Try again once blocked. Disabled while every bot is stopped, except Pause.
public enum BotPauseControl: Equatable, Sendable {
    case pause, resume, tryAgain

    public static func of(_ status: BotStatus) -> BotPauseControl? {
        switch status {
        case .idle, .working, .waitingApproval: .pause
        case .paused, .stopped: .resume
        case .blocked: .tryAgain
        case .unknown: nil
        }
    }

    public var title: String {
        switch self {
        case .pause: "Pause"
        case .resume: "Resume"
        case .tryAgain: "Try again"
        }
    }

    public var systemImage: String {
        switch self {
        case .pause: "pause.fill"
        case .resume: "play.fill"
        case .tryAgain: "arrow.clockwise"
        }
    }

    public var help: String {
        switch self {
        case .pause: "Stop the bot after its current action, until you resume it"
        case .resume: "Let the bot work again"
        case .tryAgain: "Start the bot again"
        }
    }

    /// The toast title when the daemon refuses.
    public var failure: String {
        switch self {
        case .pause: "Could not pause the bot"
        case .resume: "Could not resume the bot"
        case .tryAgain: "Could not start the bot again"
        }
    }

    /// Resume and Try again need the global stop lifted first.
    public func isEnabled(allStopped: Bool) -> Bool {
        self == .pause || !allStopped
    }

    /// Accessibility identifier (E2E bench).
    public var identifier: String { "fd.bot.header.pause" }
}

/// Values of the rows that need a request: channels, team and scheduled tasks. Read once when the
/// settings open; a failed read leaves the value empty.
@MainActor @Observable
public final class BotSettingsValues {
    public private(set) var channels: BotChannelsDTO?
    public private(set) var reachable: Int?
    public private(set) var schedules: Int?

    public init() {}

    public func refresh(_ botId: String, store: FondationStoreViewModel) async {
        async let c = store.botChannels(botId: botId)
        async let t = store.botTeam(botId)
        async let s = store.botSchedules(botId)
        if case .success(let dto) = await c { channels = dto }
        if let team = await t { reachable = team.reachable.count }
        schedules = await s.count
    }

    public func value(_ item: BotSettingsItem) -> String? {
        switch item {
        case .channels: BotSettingsSummary.channels(channels)
        case .team: BotSettingsSummary.team(reachable)
        case .schedules: BotSettingsSummary.schedules(schedules)
        default: nil
        }
    }
}
