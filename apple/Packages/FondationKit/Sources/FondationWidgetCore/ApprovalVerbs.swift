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
    case decline

    /// Reads the mode string `respondApproval(mode:)` takes ("once", "session", "deny").
    public init?(mode: String) {
        switch mode.lowercased() {
        case "once": self = .once
        case "session": self = .session
        case "deny", "decline": self = .decline
        default: return nil
        }
    }

    /// Mode for `respondApproval(mode:)`.
    public var mode: String {
        switch self {
        case .once: "once"
        case .session: "session"
        case .decline: "deny"
        }
    }

    /// The daemon's decision string, also the E2E value of `fd.approval.decision`.
    public var decision: String {
        switch self {
        case .once: "approve_once"
        case .session: "approve_session"
        case .decline: "decline"
        }
    }

    /// Decision of the child thread approvals endpoint (`/child-approvals/{id}`).
    public var childDecision: String {
        switch self {
        case .once: "accept"
        case .session: "acceptForSession"
        case .decline: "decline"
        }
    }

    public var approves: Bool { self != .decline }

    /// The word of the gray line once answered.
    public var outcome: String {
        switch self {
        case .once: "Allowed"
        case .session: "Allowed for this session"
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
    case declineWithNote

    /// The two buttons of a card, secondary first.
    public static let buttons: [ApprovalVerb] = [.notNow, .allow]

    /// Button or menu title. `app` names the app of "Always allow <App>".
    public func title(app: String? = nil) -> String {
        switch self {
        case .allow: "Allow"
        case .notNow: "Not now"
        case .allowOnce: "Allow once"
        case .allowSession: "Allow for this session"
        case .alwaysAllowApp:
            if let app = app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty { "Always allow \(app)" } else { "Always allow this app" }
        case .declineWithNote: "Decline with a note…"
        }
    }

    /// SF Symbol (menus, notification actions, Live Activity buttons).
    public var systemImage: String {
        switch self {
        case .allow, .allowOnce: "checkmark"
        case .notNow: "xmark"
        case .allowSession: "checkmark.circle"
        case .alwaysAllowApp: "checkmark.seal"
        case .declineWithNote: "text.bubble"
        }
    }

    /// What the verb sends for this subject.
    public func scope(for subject: ApprovalSubject) -> ApprovalScope {
        switch self {
        case .allow: .once
        case .allowOnce: .once
        case .allowSession, .alwaysAllowApp: .session
        case .notNow, .declineWithNote: .decline
        }
    }

    public var declines: Bool { self == .notNow || self == .declineWithNote }

    /// VoiceOver hint.
    public func hint(for subject: ApprovalSubject) -> String {
        switch scope(for: subject) {
        case .once: "Allows this action once"
        case .session: self == .alwaysAllowApp ? "Allows this app from now on" : "Allows this action and the rest of the task"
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
}

/// Fixed words around the verbs.
public enum ApprovalWords {
    /// Header of an open card.
    public static let header = "Needs your OK"
    /// Gray line of a request that closed without an answer.
    public static let expired = "Expired"
    /// Gray line of a request closed because the run stopped before an answer.
    public static let stopped = "Stopped"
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
