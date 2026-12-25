import Foundation

// [bots] Design v4: the words every bot screen uses (iPhone and Mac). One status word per bot,
// the current action under its name while it works, and what its approval card says.

/// The one status word of a bot, the same in the Chats strip, the thread header and the Mac
/// sidebar: "Needs you", "Working", "Sleeping" or "Paused". Words, symbols and colors come from
/// `FStatus`; only "Needs you" is drawn in amber.
public enum BotStatusWord: String, CaseIterable, Sendable {
    case needsYou, working, sleeping, paused

    /// The shared status this word stands for.
    public var status: FStatus {
        switch self {
        case .needsYou: .needsYou
        case .working: .working
        case .sleeping: .idle
        case .paused: .paused
        }
    }

    public var label: String { status.label }

    /// True only for "Needs you": the amber dot, word and ring.
    public var isNeedsYou: Bool { self == .needsYou }

    /// The word for a bot's state (see `FStatus.init(bot:waiting:allStopped:)`).
    /// - `waiting`: cards or items waiting for the user (open approvals, "Needs you" of a proactive bot).
    /// - `allStopped`: the global stop is on.
    public static func of(status: BotStatus, waiting: Bool, allStopped: Bool) -> BotStatusWord {
        switch FStatus(bot: status, waiting: waiting, allStopped: allStopped) {
        case .needsYou: .needsYou
        case .working: .working
        case .paused, .stopped: .paused
        default: .sleeping
        }
    }

    public static func of(_ bot: Bot, waiting: Bool, allStopped: Bool) -> BotStatusWord {
        of(status: bot.status, waiting: waiting, allStopped: allStopped)
    }
}

/// What the bot is doing right now, for the thread header while it works ("Reading invoices").
public enum BotCurrentAction {
    /// The newest item of the running turn when it is a step still in progress with a title. Nil
    /// otherwise (the header then shows the status word).
    public static func text(page: TimelinePage?, bot: Bot) -> String? {
        guard bot.status == .working, let page, page.thread.id == bot.homeThreadId else { return nil }
        let runId = page.thread.runState.runId
        guard let last = page.items.last(where: { $0.runId == runId || runId == nil }) else { return nil }
        switch last.kind.type {
        case "user_message", "assistant_message", "approval_request", "user_input_request", "error", "system_notice":
            return nil
        default:
            break
        }
        let active: Bool = {
            if last.kind.streaming == true { return true }
            guard let s = last.kind.status?.lowercased() else { return false }
            return ["in_progress", "inprogress", "running", "active", "started", "pending"].contains(s)
        }()
        guard active else { return nil }
        let raw = (last.kind.title ?? last.kind.summary ?? last.kind.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let line = BotApprovalText.humanize(raw.components(separatedBy: .newlines).first ?? raw)
        return line.count > 60 ? String(line.prefix(59)) + "…" : line
    }
}

/// What a bot's approval card says (design v4): the bot's own words, never a generated plan.
public enum BotApprovalCardText {
    /// The latest assistant message of the card's turn, written before the card. Falls back to the
    /// card's action in plain words ("Open TextEdit").
    public static func message(for card: TurnItem, in items: [TurnItem]) -> String {
        // The use of a saved password names the item and the site itself, never the bot's words (#2).
        if let title = card.secretApprovalTitle { return title }
        let said = items.last { item in
            item.runId == card.runId && item.kind.type == "assistant_message" && item.ordinal < card.ordinal
                && !(item.kind.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let text = said?.kind.text?.trimmingCharacters(in: .whitespacesAndNewlines) { return text }
        return fallback(card)
    }

    /// The card's action in plain words.
    public static func fallback(_ card: TurnItem) -> String {
        card.secretApprovalShortTitle
            ?? BotApprovalText.humanize(card.kind.command ?? card.kind.title ?? card.kind.name ?? "Approve an action")
    }

    /// The action itself, for the box under the words of the bot. Nil when the message is the action.
    public static func action(_ card: TurnItem, message: String) -> String? {
        if card.isSecretApproval { return card.kind.command }
        let action = fallback(card)
        return action == message ? nil : action
    }

    /// The app the card acts in (a bundle id), from its title ("click in com.apple.TextEdit") or detail.
    public static func targetApp(_ card: TurnItem) -> String? {
        guard !card.isSecretApproval else { return nil }
        for text in [card.kind.title, card.kind.command, card.kind.name] {
            if let t = text, let id = BotAppName.bundleId(inAction: t) { return id }
        }
        return nil
    }

    /// "TextEdit is new for Ops" when the card's app is not in the bot's allowed apps, else nil.
    public static func newAppLine(_ card: TurnItem, bot: Bot) -> String? {
        guard let app = targetApp(card), !isAllowed(app, bot: bot) else { return nil }
        return "\(BotAppName.displayName(app)) is new for \(bot.name)"
    }

    /// Bundle ids compare without case, as the daemon does.
    public static func isAllowed(_ bundleId: String, bot: Bot) -> Bool {
        bot.policy.allowedApps.contains { $0.caseInsensitiveCompare(bundleId) == .orderedSame }
    }
}
