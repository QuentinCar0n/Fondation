import Foundation

// [BOT-10] Guided setup of a bot's Telegram and iMessage channels, shared by the Mac and iOS.
// Pure: every step and every state comes from the daemon's channel view
// (`FondationAPI+BotChannels.swift`), so the guide checks itself as the daemon reports progress.

/// One numbered line of a channel guide.
public struct BotChannelGuideStep: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        /// Done: a green check.
        case done
        /// Not done yet: the step's number.
        case todo
        /// Blocked on the user (a missing permission): needs an action now.
        case needsAction
    }

    /// What the step asks for, to pick its action in the view.
    public enum Kind: String, Sendable {
        case createBot, pasteToken, allowYourself
        case helper, fullDiskAccess, automation, addSenders
    }

    public var id: String { kind.rawValue }
    public let kind: Kind
    public let number: Int
    public let title: String
    /// Short result on the right ("Token saved", "Quentin"), or a hint while not done.
    public let detail: String?
    public let state: State
    /// A page that helps with the step (BotFather, the bot's chat), opened by the app.
    public let link: URL?

    public init(kind: Kind, number: Int, title: String, detail: String? = nil, state: State, link: URL? = nil) {
        self.kind = kind
        self.number = number
        self.title = title
        self.detail = detail
        self.state = state
        self.link = link
    }
}

/// Tone of a channel's status in its card header.
public enum BotChannelTone: Equatable, Sendable { case off, pending, connected, error }

/// A person allowed to reach the bot: the name first, the raw id as subtitle.
public struct BotChannelPerson: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    /// The Telegram user id or the handle, under the name; nil when the name is the id.
    public let subtitle: String?

    public init(id: String, name: String, subtitle: String?) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
    }
}

public enum BotChannelGuide {
    public static let botFatherURL = URL(string: "https://t.me/BotFather")!
    /// System Settings panes, opened from the Mac only.
    public static let fullDiskAccessURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    public static let automationURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

    /// `lastErrorCode` values the guide reads (`statusCodes` in `docs/bots/error-codes.json`).
    public static let automationCode = "automation_messages"
    public static let helperUnavailableCode = "helper_unavailable"
    public static let tokenRefusedCode = "token_refused"

    // MARK: Header

    /// Status of a channel for its card header: the same words as `BotChannelHealth`, cut to the
    /// first sentence (the full text shows under the guide when it is an error).
    public static func header(_ status: BotChannelStatusDTO?, enabled: Bool) -> (text: String, tone: BotChannelTone) {
        guard let status else { return ("Not set up", .off) }
        let label = BotChannelHealth.label(status, enabled: enabled)
        if label.isError { return (status.health == "error" ? "Stopped" : "Connected, with a problem", .error) }
        guard enabled else { return ("Off", .off) }
        switch status.health {
        case "connected": return ("Connected", .connected)
        case "connecting": return ("Connecting…", .pending)
        default: return ("Off", .off)
        }
    }

    /// "3 messages from unknown senders", nil when there are none.
    public static func ignoredText(_ status: BotChannelStatusDTO?) -> String? {
        guard let n = status?.ignoredUnknown, n > 0 else { return nil }
        return n == 1 ? "1 message from an unknown sender" : "\(n) messages from unknown senders"
    }

    // MARK: Telegram

    /// 1 Create a bot with @BotFather, 2 Paste its token, 3 Message your bot, then allow yourself.
    public static func telegram(_ t: TelegramChannelDTO?) -> [BotChannelGuideStep] {
        let hasToken = t?.hasToken == true
        let refused = t?.status.lastErrorCode == tokenRefusedCode
        let username = t?.botUsername
        let people = telegramPeople(t)
        let waiting = telegramWaiting(t).count
        var allowDetail: String?
        if let first = people.first {
            allowDetail = people.count > 1 ? "\(first.name) and \(people.count - 1) more" : first.name
        } else if waiting > 0 {
            allowDetail = waiting == 1 ? "1 person wrote: allow below" : "\(waiting) people wrote: allow below"
        } else if let username {
            allowDetail = "Write to @\(username)"
        }
        return [
            BotChannelGuideStep(kind: .createBot, number: 1, title: "Create a bot with @BotFather",
                                detail: hasToken ? nil : "Send /newbot", state: hasToken ? .done : .todo, link: botFatherURL),
            BotChannelGuideStep(kind: .pasteToken, number: 2, title: "Paste its token",
                                detail: refused ? "Telegram refused it" : hasToken ? (username.map { "@\($0)" } ?? "Token saved") : nil,
                                state: refused ? .needsAction : hasToken ? .done : .todo),
            BotChannelGuideStep(kind: .allowYourself, number: 3, title: "Message your bot, then allow yourself",
                                detail: allowDetail,
                                state: !people.isEmpty ? .done : waiting > 0 ? .needsAction : .todo,
                                link: username.flatMap { URL(string: "https://t.me/\($0)") }),
        ]
    }

    /// Allowed Telegram users, named from the recent senders when the daemon saw them.
    public static func telegramPeople(_ t: TelegramChannelDTO?) -> [BotChannelPerson] {
        guard let t else { return [] }
        return t.allowedUserIds.map { id in
            let key = String(id)
            if let s = t.recentUnknown.first(where: { $0.userId == id }), s.name != "Unknown sender" {
                return BotChannelPerson(id: key, name: s.name, subtitle: key)
            }
            return BotChannelPerson(id: key, name: key, subtitle: nil)
        }
    }

    /// Recent senders not on the list yet, with a user id that can be allowed.
    public static func telegramWaiting(_ t: TelegramChannelDTO?) -> [UnknownSenderDTO] {
        guard let t else { return [] }
        let allowed = Set(t.allowedUserIds)
        return t.recentUnknown.filter { s in s.userId.map { !allowed.contains($0) } ?? false }
    }

    // MARK: iMessage

    /// Prerequisites on the Mac, then the people allowed. A prerequisite is checked once the
    /// channel runs without its error code; before that it shows its number.
    public static func imessage(_ m: IMessageChannelDTO?) -> [BotChannelGuideStep] {
        let code = m?.status.lastErrorCode
        let running = m?.enabled == true && m?.status.health == "connected"
        func state(_ blockingCode: String, doneWhen: Bool) -> BotChannelGuideStep.State {
            code == blockingCode ? .needsAction : doneWhen ? .done : .todo
        }
        let helperState = state(helperUnavailableCode, doneWhen: running)
        let diskState = state(BotChannelStatusDTO.fullDiskAccessCode, doneWhen: running)
        // Automation is asked at the first reply: proven only once a message came and no error said otherwise.
        let automationState = state(automationCode, doneWhen: running && m?.status.lastMessageMs != nil)
        let handles = m?.allowedHandles ?? []
        return [
            BotChannelGuideStep(kind: .helper, number: 1, title: "Fondation Computer Helper is running",
                                detail: helperState == .needsAction ? "Open Fondation on the Mac" : nil, state: helperState),
            BotChannelGuideStep(kind: .fullDiskAccess, number: 2, title: "Full Disk Access for the helper",
                                detail: diskState == .needsAction ? "Not allowed" : nil, state: diskState),
            BotChannelGuideStep(kind: .automation, number: 3, title: "Fondation may control Messages",
                                detail: automationState == .needsAction ? "Not allowed" : automationState == .todo ? "Asked at the first reply" : nil,
                                state: automationState),
            BotChannelGuideStep(kind: .addSenders, number: 4, title: "Add who can write to it",
                                detail: handles.first.map { handles.count > 1 ? "\($0) and \(handles.count - 1) more" : $0 },
                                state: handles.isEmpty ? .todo : .done),
        ]
    }

    /// Allowed iMessage senders: the handle is the name (no contact lookup).
    public static func imessagePeople(_ m: IMessageChannelDTO?) -> [BotChannelPerson] {
        (m?.allowedHandles ?? []).map { BotChannelPerson(id: $0, name: $0, subtitle: nil) }
    }
}
