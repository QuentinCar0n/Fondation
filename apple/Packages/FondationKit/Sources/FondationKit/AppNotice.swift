import Foundation

// Actionable notices: one model for everything that waits for the user's answer (a device that
// wants to join the account, a device that wants to connect to this machine, a remote desktop
// request, a bot approval) plus short connection notices. The Mac and iOS apps show them the
// same way, from `NoticeCenter.shared`:
//
// - a Liquid Glass banner at the top of the window with the action buttons (`NoticeSurfaceHost`);
// - the bell in the header, with a badge, opening the inbox (`NoticeInboxButton`, `NoticeInbox`);
// - a system notification with the same buttons when the app is in the background
//   (`SystemAppNoticeDelivery`).
//
// Answering on any surface runs the notice's handler once, then resolves the notice everywhere:
// the banner leaves, the system notification is withdrawn, the inbox moves it to Recent.
//
// A source posts with `NoticeCenter.shared.post(_:handler:)`, and calls
// `NoticeCenter.shared.withdraw(notice:)` when the request ends elsewhere (answered on another
// device, expired, cancelled). The book below is a pure value type, covered by unit tests.

public enum AppNoticeKind: String, Codable, CaseIterable, Sendable {
    /// A device wants to join the Fondation account.
    case deviceApproval
    /// A device wants to connect to this machine ("Require approval for new devices").
    case pairingRequest
    /// A device asks to control this Mac's screen.
    case remoteDesktopConsent
    /// A bot waits for an OK.
    case botApproval
    /// The connection to a machine was lost or came back.
    case connection
    case runFinished, runFailed
    case info
    /// An extension waits for an OK (it runs outside any thread: ExtensionNotices.swift).
    case extensionApproval
    /// An extension was stopped after repeated crashes.
    case extensionStopped

    public var systemImage: String {
        switch self {
        case .deviceApproval: return "person.badge.key.fill"
        case .pairingRequest: return "iphone.badge.play"
        case .remoteDesktopConsent: return "display"
        case .botApproval: return "hand.raised.fill"
        case .connection: return "wifi.exclamationmark"
        case .runFinished: return "checkmark.circle.fill"
        case .runFailed: return "xmark.octagon.fill"
        case .info: return "info.circle.fill"
        case .extensionApproval: return "puzzlepiece.extension.fill"
        case .extensionStopped: return "exclamationmark.triangle.fill"
        }
    }

    /// Short label in the inbox.
    public var label: String {
        switch self {
        case .deviceApproval: return "New device"
        case .pairingRequest: return "Connection request"
        case .remoteDesktopConsent: return "Remote desktop"
        case .botApproval: return "Bot approval"
        case .connection: return "Connection"
        case .runFinished: return "Run finished"
        case .runFailed: return "Run failed"
        case .info: return "Information"
        case .extensionApproval: return "Extension approval"
        case .extensionStopped: return "Extension stopped"
        }
    }

    /// System notification category, one per kind.
    public var categoryIdentifier: String { "fondation.notice.\(rawValue)" }

    /// The buttons a notification of this kind can show (iOS and macOS need them registered ahead).
    public var standardActions: [AppNoticeAction] {
        switch self {
        case .deviceApproval, .pairingRequest, .botApproval: return [.approve, .deny]
        case .extensionApproval: return ExtensionNotices.approvalActions
        case .remoteDesktopConsent: return [.allowOnce, .alwaysAllow, .deny]
        case .connection: return [.retry]
        case .runFinished, .runFailed: return [.open]
        case .info, .extensionStopped: return []
        }
    }
}

public struct AppNoticeAction: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable { case primary, secondary, destructive }
    public var id: String
    public var title: String
    public var role: Role

    public init(id: String, title: String, role: Role = .secondary) {
        self.id = id
        self.title = title
        self.role = role
    }

    // [CORE-1] Approval words: Allow and Not now, as on approval cards (ids stay for the wire).
    public static let approve = AppNoticeAction(id: "approve", title: ApprovalVerb.allow.title(), role: .primary)
    public static let deny = AppNoticeAction(id: "deny", title: ApprovalVerb.notNow.title(), role: .destructive)
    public static let allowOnce = AppNoticeAction(id: "allowOnce", title: "Allow once", role: .primary)
    public static let alwaysAllow = AppNoticeAction(id: "alwaysAllow", title: "Always allow", role: .secondary)
    public static let retry = AppNoticeAction(id: "retry", title: "Retry", role: .secondary)
    public static let open = AppNoticeAction(id: "open", title: "Open", role: .secondary)

    /// Button order: destructive first, primary last (trailing), as in system alerts.
    public static func displayOrder(_ actions: [AppNoticeAction]) -> [AppNoticeAction] {
        let rank: [Role: Int] = [.destructive: 0, .secondary: 1, .primary: 2]
        return actions.enumerated()
            .sorted { (rank[$0.element.role] ?? 1, $0.offset) < (rank[$1.element.role] ?? 1, $1.offset) }
            .map(\.element)
    }
}

public enum AppNoticeState: String, Codable, Sendable {
    /// Waits for an answer (or, without actions, is current).
    case pending
    /// Answered here (`outcome` holds the action id) or elsewhere (`outcome` nil).
    case resolved
    /// Its time ran out.
    case expired
}

public struct AppNotice: Codable, Equatable, Identifiable, Sendable {
    /// Stable id from the source (`AppNoticeID`): posting it again updates the notice.
    public var id: String
    public var kind: AppNoticeKind
    public var title: String
    public var body: String
    /// The device or machine it is about ("Alex's iPhone"), shown under the title.
    public var source: String?
    public var actions: [AppNoticeAction]
    public var createdAt: Date
    public var expiresAt: Date?
    public var state: AppNoticeState
    /// The action that answered it, when answered here.
    public var outcome: String?
    public var resolvedAt: Date?
    /// Banner and system notification when it arrives. Off: inbox only.
    public var alert: Bool
    /// A thread to open from the inbox.
    public var threadId: String?
    /// The code to compare with the one on the other device. A card shows it on its own line
    /// under `sentence`; `body` keeps it inside the text, for the system notification.
    public var code: String?

    public init(id: String, kind: AppNoticeKind, title: String, body: String = "", source: String? = nil,
                actions: [AppNoticeAction]? = nil, createdAt: Date = Date(), expiresAt: Date? = nil,
                state: AppNoticeState = .pending, alert: Bool = true, threadId: String? = nil,
                code: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.body = body
        self.source = source
        self.actions = actions ?? kind.standardActions
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.state = state
        self.alert = alert
        self.threadId = threadId
        self.code = code
    }

    static func compareBody(_ code: String) -> String { "Approve only if it shows code \(code)." }

    /// The text of a card: without the code, which is on the next line.
    var sentence: String { code == nil ? body : "Approve only if it shows this code." }

    /// Waits for the user: pending with at least one button.
    public var needsAnswer: Bool { state == .pending && !actions.isEmpty }

    /// "Allowed", "Declined", "Expired" under a notice in Recent.
    public var outcomeLabel: String? {
        switch state {
        case .pending: return nil
        case .expired: return "Expired"
        case .resolved:
            switch outcome {
            case AppNoticeAction.approve.id: return ApprovalWords.outcome(.once)
            case AppNoticeAction.deny.id: return ApprovalWords.outcome(.decline)
            case AppNoticeAction.allowOnce.id: return "Allowed once"
            case AppNoticeAction.alwaysAllow.id: return "Always allowed"
            case ApprovalScope.session.decision: return ApprovalWords.outcome(.session)
            case nil: return kind == .connection ? "Back online" : "Answered elsewhere"
            default: return "Done"
            }
        }
    }
}

/// Stable ids, so a source and the other surfaces agree on which notice is which.
public enum AppNoticeID {
    /// `code`: the one the notice shows. A device whose keys changed is another request.
    public static func accountDevice(_ deviceId: String, code: String) -> String { "device:\(deviceId):\(code)" }
    public static func pairRequest(_ requestId: String) -> String { "pair:\(requestId)" }
    public static func remoteDesktop(_ requestId: String) -> String { "desktop:\(requestId)" }
    public static func connection(_ machine: String) -> String { "connection:\(machine)" }
    public static func bot(_ requestId: String) -> String { "bot:\(requestId)" }
}

/// Runs an action of a notice. Returns true when the answer went through (the notice resolves).
public typealias AppNoticeHandler = @MainActor (String) async -> Bool

// MARK: - Book

/// Pending and recent notices, and which ones show a banner. Pure: tested without UI.
public struct AppNoticeBook: Equatable, Sendable {
    public enum PostResult: Equatable, Sendable { case new, updated, ignored }

    /// Newest first.
    public private(set) var notices: [AppNotice] = []
    /// Notices with a banner on screen, oldest first (the first one shows).
    public private(set) var bannerIds: [String] = []
    /// Answered or expired notices kept for the inbox.
    public var recentLimit = 40

    public init() {}

    public func notice(_ id: String) -> AppNotice? { notices.first { $0.id == id } }

    public var pending: [AppNotice] { notices.filter { $0.state == .pending } }
    public var recent: [AppNotice] { notices.filter { $0.state != .pending } }
    public var needsAnswerCount: Int { notices.filter(\.needsAnswer).count }
    public var banners: [AppNotice] { bannerIds.compactMap(notice) }

    /// Adds or refreshes a notice. A notice already answered is not brought back by a late
    /// read of the source; a new request needs a new id.
    @discardableResult
    public mutating func post(_ n: AppNotice) -> PostResult {
        if let i = notices.firstIndex(where: { $0.id == n.id }) {
            guard notices[i].state == .pending else { return .ignored }
            var u = n
            u.createdAt = notices[i].createdAt
            if notices[i] == u { return .ignored }
            notices[i] = u
            if u.state != .pending { bannerIds.removeAll { $0 == u.id } }
            return .updated
        }
        notices.insert(n, at: 0)
        if n.state == .pending && n.alert { bannerIds.append(n.id) }
        prune()
        return .new
    }

    /// The notice ended: answered (`outcome` = action id), answered elsewhere (nil) or expired.
    @discardableResult
    public mutating func resolve(_ id: String, state: AppNoticeState = .resolved, outcome: String? = nil, at: Date) -> Bool {
        guard let i = notices.firstIndex(where: { $0.id == id }), notices[i].state == .pending else { return false }
        notices[i].state = state
        notices[i].outcome = outcome
        notices[i].resolvedAt = at
        bannerIds.removeAll { $0 == id }
        // Recent stays newest first by when it ended.
        let n = notices.remove(at: i)
        let firstRecent = notices.firstIndex { $0.state != .pending } ?? notices.endIndex
        notices.insert(n, at: firstRecent)
        prune()
        return true
    }

    /// Expires what ran out of time. Returns their ids.
    @discardableResult
    public mutating func expire(now: Date) -> [String] {
        let gone = notices.filter { $0.state == .pending && ($0.expiresAt.map { $0 <= now } ?? false) }.map(\.id)
        for id in gone { resolve(id, state: .expired, at: now) }
        return gone
    }

    public var nextExpiry: Date? { pending.compactMap(\.expiresAt).min() }

    /// Closes the banner only: the notice stays pending in the inbox.
    public mutating func hideBanner(_ id: String) { bannerIds.removeAll { $0 == id } }

    public mutating func removeRecent() { notices.removeAll { $0.state != .pending } }

    /// Removes one answered or expired notice; a pending one stays (it still waits for an answer).
    public mutating func removeRecent(_ id: String) { notices.removeAll { $0.id == id && $0.state != .pending } }

    private mutating func prune() {
        let recent = notices.filter { $0.state != .pending }
        guard recent.count > recentLimit else { return }
        let drop = Set(recent.suffix(recent.count - recentLimit).map(\.id))
        notices.removeAll { drop.contains($0.id) }
    }
}
