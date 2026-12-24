import Foundation

// [CORE-1] The one approval vocabulary: thread cards, bot cards, Today, notifications and Live
// Activities, on the Mac and on iOS. Every surface takes its words, symbols and scopes from here.
// Lives in FondationWidgetCore so the widget and notification extensions read it too; FondationKit
// re-exports it.
//
//   Allow            primary. Once for a thread command, the rest of the task for a bot.
//   Not now          secondary. Declines.
//   More (ellipsis)  Allow once, Allow for this session, Always allow <App> (bots), Decline with a note.
//   Answered         one gray line: "Allowed for this session · git push".
//
// A card that asks to use a saved password (#2, SecretApprovalID) says "Allow once" on its primary
// button and holds "Allow for this session" and "Always allow" in More, as far as the daemon offers them.
// The card of a locked password manager says "Unlock" there.

/// Who asks for the approval. It sets what the primary "Allow" means.
public enum ApprovalSubject: String, Sendable, CaseIterable, Codable {
    /// A command or a file change in a thread: Allow answers once.
    case command
    /// A bot acting on the Mac: Allow answers once, like a thread; More offers the session.
    case bot
}

/// What the daemon receives. The backend scopes do not change; only words and form align.
public enum ApprovalScope: String, Sendable, CaseIterable, Codable {
    case once
    case session
    /// Only for the use of a saved password (#2): kept by the daemon until it is removed in Settings.
    case always
    case decline

    /// Reads the mode string `respondApproval(mode:)` takes ("once", "session", "always", "deny").
    public init?(mode: String) {
        switch mode.lowercased() {
        case "once": self = .once
        case "session": self = .session
        case "always": self = .always
        case "deny", "decline": self = .decline
        default: return nil
        }
    }

    /// Mode for `respondApproval(mode:)`.
    public var mode: String {
        switch self {
        case .once: "once"
        case .session: "session"
        case .always: "always"
        case .decline: "deny"
        }
    }

    /// The daemon's decision string, also the E2E value of `fd.approval.decision`.
    public var decision: String {
        switch self {
        case .once: "approve_once"
        case .session: "approve_session"
        case .always: "approve_always"
        case .decline: "decline"
        }
    }

    /// Decision of the child thread approvals endpoint (`/child-approvals/{id}`).
    public var childDecision: String {
        switch self {
        case .once: "accept"
        case .session: "acceptForSession"
        case .always: "acceptAlways"
        case .decline: "decline"
        }
    }

    public var approves: Bool { self != .decline }

    /// The word of the gray line once answered.
    public var outcome: String {
        switch self {
        case .once: "Allowed"
        case .session: "Allowed for this session"
        case .always: "Always allowed"
        case .decline: "Declined"
        }
    }
}

/// One verb a person can answer an approval with.
public enum ApprovalVerb: String, Sendable, CaseIterable, Codable {
    case allow
    case notNow
    case allowOnce
    case allowSession
    case alwaysAllowApp
    /// The use of a saved password, from now on (#2).
    case alwaysAllow
    /// Unlock the password manager on the Mac (#2). Sent as once.
    case unlock
    case declineWithNote

    /// The two buttons of a card, secondary first.
    public static let buttons: [ApprovalVerb] = [.notNow, .allow]
    /// The two buttons of a saved password card, secondary first.
    public static let secretButtons: [ApprovalVerb] = [.notNow, .allowOnce]

    /// The primary button of the card that asks this request.
    public static func primary(requestId: String?) -> ApprovalVerb {
        if SecretApprovalID.isUnlock(requestId) { return .unlock }
        return SecretApprovalID.matches(requestId) ? .allowOnce : .allow
    }

    #if os(macOS)
    private static let unlockTitle = "Unlock"
    #else
    private static let unlockTitle = "Unlock on Mac"
    #endif

    /// Button or menu title. `app` names the app of "Always allow <App>".
    public func title(app: String? = nil) -> String {
        switch self {
        case .allow: "Allow"
        case .notNow: "Not now"
        case .allowOnce: "Allow once"
        case .allowSession: "Allow for this session"
        case .alwaysAllowApp:
            if let app = app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty { "Always allow \(app)" } else { "Always allow this app" }
        case .alwaysAllow: "Always allow"
        case .unlock: Self.unlockTitle
        case .declineWithNote: "Decline with a note…"
        }
    }

    /// SF Symbol (menus, notification actions, Live Activity buttons).
    public var systemImage: String {
        switch self {
        case .allow, .allowOnce: "checkmark"
        case .notNow: "xmark"
        case .allowSession: "checkmark.circle"
        case .alwaysAllowApp, .alwaysAllow: "checkmark.seal"
        case .unlock: "lock.open"
        case .declineWithNote: "text.bubble"
        }
    }

    /// What the verb sends for this subject.
    public func scope(for subject: ApprovalSubject) -> ApprovalScope {
        switch self {
        case .allow: .once
        case .allowOnce, .unlock: .once
        case .allowSession, .alwaysAllowApp: .session
        case .alwaysAllow: .always
        case .notNow, .declineWithNote: .decline
        }
    }

    public var declines: Bool { self == .notNow || self == .declineWithNote }

    /// VoiceOver hint.
    public func hint(for subject: ApprovalSubject) -> String {
        switch scope(for: subject) {
        case .once: self == .unlock ? "Opens the password manager on the Mac to unlock it" : "Allows this action once"
        case .session: self == .alwaysAllowApp ? "Allows this app from now on" : "Allows this action and the rest of the task"
        case .always: "Allows this use until you remove it in Settings"
        case .decline: self == .declineWithNote ? "Declines and tells the agent why" : "Declines this action"
        }
    }

    /// Verbs of the "More options" menu, in order. "Always allow <App>" only for a bot with a
    /// known app not yet allowed; the note only where the endpoint takes one.
    public static func more(for subject: ApprovalSubject, appName: String? = nil, allowsNote: Bool = true) -> [ApprovalVerb] {
        var verbs: [ApprovalVerb] = [.allowOnce, .allowSession]
        if subject == .bot, let appName, !appName.isEmpty { verbs.append(.alwaysAllowApp) }
        if allowsNote { verbs.append(.declineWithNote) }
        return verbs
    }

    /// "More options" of a saved password card: what the daemon offers beyond its two buttons.
    public static func moreForSecret(choices: [ApprovalScope]) -> [ApprovalVerb] {
        (choices.contains(.session) ? [.allowSession] : []) + (choices.contains(.always) ? [.alwaysAllow] : [])
    }
}

/// Fixed words around the verbs.
public enum ApprovalWords {
    /// Header of an open card.
    public static let header = "Needs your OK"
    /// Gray line of a request that closed without an answer.
    public static let expired = "Expired"
    /// Gray line of a request closed because the run stopped before an answer.
    public static let stopped = "Stopped"
    /// Gray line of an unlock card: the answer asks for it, the person unlocks on the Mac.
    public static let unlockRequested = "Unlock requested"
    public static let moreOptions = "More options"
    public static let cannotRespond = "This connection cannot respond to approvals."
    /// "Decline with a note" prompt.
    public static let noteTitle = "Decline with a note"
    public static let notePrompt = "Tell the agent what to do instead."
    public static let notePlaceholder = "Note"
    public static let noteSend = "Decline"
    public static let cancel = "Cancel"

    /// "Allowed", "Allowed for this session", "Declined", or "Expired" without a decision.
    public static func outcome(_ scope: ApprovalScope?) -> String { scope?.outcome ?? expired }

    /// The gray line once answered: "Allowed for this session · git push".
    public static func trace(_ scope: ApprovalScope?, action: String) -> String {
        let a = action.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? outcome(scope) : "\(outcome(scope)) · \(a)"
    }
}
