import Foundation
import UserNotifications
#if os(macOS)
import AppKit
#endif

// The actionable side of `NoticeCenter` (model in AppNotice.swift). Sources post here; the
// banner, the inbox and the system notification all answer through `perform`.

@MainActor
public protocol AppNoticeDelivery: AnyObject {
    /// Shows or replaces the system notification of a notice.
    func deliver(_ notice: AppNotice)
    func withdraw(ids: [String])
}

@MainActor
public extension NoticeCenter {
    // MARK: Reading

    /// Notices waiting for the user, newest first.
    var pendingNotices: [AppNotice] { appBook.pending }
    /// Answered or expired notices.
    var recentNotices: [AppNotice] { appBook.recent }
    /// Thread approvals and questions still open (bots included): they also need the user.
    var openApprovals: [NoticeRecord] { history.filter { $0.category.staysOpen && !$0.resolved } }
    /// The bell's badge: everything that waits for an answer.
    var needsYouCount: Int { appBook.needsAnswerCount + openApprovals.count }

    // MARK: Sources

    /// Posts or refreshes a notice. `handler` runs the action the user picks (on any surface)
    /// and returns whether it went through. Posting an id already answered does nothing.
    func post(_ notice: AppNotice, handler: AppNoticeHandler? = nil) {
        if let handler { appHandlers[notice.id] = handler }
        let result = appBook.post(notice)
        if result == .new, notice.alert, notice.state == .pending {
            appDelivery?.deliver(notice)
            if let r = record(notice) { deliverer?.haptic(r) }
        }
        if let early = earlyAnswers.removeValue(forKey: notice.id) {
            Task { await perform(early, on: notice.id) }
        }
        scheduleNoticeExpiry()
    }

    /// The request ended without an answer here (answered on another device or surface the
    /// source does not route through here, expired, cancelled). Every surface lets it go.
    func withdraw(notice id: String, expired: Bool = false) {
        guard appBook.resolve(id, state: expired ? .expired : .resolved, outcome: nil, at: now()) else { return }
        finish(id)
    }

    /// The notice was answered through another path (Settings, the helper's panel) with this
    /// action: same as `withdraw`, but Recent says what was chosen.
    func resolve(notice id: String, outcome: String) {
        guard appBook.resolve(id, outcome: outcome, at: now()) else { return }
        finish(id)
    }

    // MARK: Answers

    /// Runs an action of a notice: from the banner, the inbox, a system notification or a
    /// Settings button. Runs once even when two surfaces are tapped together.
    func perform(_ actionId: String, on id: String) async {
        guard let n = appBook.notice(id), n.state == .pending, !answering.contains(id) else { return }
        guard let handler = appHandlers[id] else {
            // A notice without a handler only closes (information).
            resolve(notice: id, outcome: actionId)
            return
        }
        answering.insert(id)
        answerErrors[id] = nil
        if let confirmOwner, let reason = Self.ownerConfirmationReason(kind: n.kind, action: actionId, source: n.source) {
            guard await confirmOwner(reason) else {
                answering.remove(id)
                answerErrors[id] = "Not confirmed. Nothing was sent."
                return
            }
        }
        let ok = await handler(actionId)
        answering.remove(id)
        if ok {
            resolve(notice: id, outcome: actionId)
        } else if appBook.notice(id)?.state == .pending, actionId != AppNoticeAction.retry.id {
            // Retry keeps the notice open until the condition clears: not a failure.
            answerErrors[id] = "That did not go through. Try again."
        }
    }

    /// Settings and other screens answer through here, so the banner, the inbox and the
    /// system notification follow. Without a posted notice, runs `fallback` directly, after the
    /// same owner confirmation as `perform` when `kind` and `action` need it.
    func answer(_ id: String, action: String, kind: AppNoticeKind? = nil, fallback: @escaping @MainActor () async -> Void) async {
        if appBook.notice(id)?.state == .pending, appHandlers[id] != nil {
            await perform(action, on: id)
        } else {
            if let confirmOwner, let kind, let reason = Self.ownerConfirmationReason(kind: kind, action: action, source: nil) {
                guard await confirmOwner(reason) else { return }
            }
            await fallback()
        }
    }

    /// The reason shown when an answer needs the owner's confirmation, nil when it does not:
    /// Always allow (remote desktop) and approving a device (account or this machine).
    nonisolated static func ownerConfirmationReason(kind: AppNoticeKind, action: String, source: String?) -> String? {
        let who = source.flatMap { $0.isEmpty ? nil : $0 } ?? "this device"
        if action == AppNoticeAction.alwaysAllow.id { return "always allow \(who) to control this Mac" }
        guard action == AppNoticeAction.approve.id else { return nil }
        switch kind {
        case .deviceApproval: return "approve \(who) on your Fondation account"
        case .pairingRequest: return "approve \(who) to connect to this Mac"
        default: return nil
        }
    }

    /// Closes the banner; the notice stays in the inbox.
    func hideNoticeBanner(_ id: String) { appBook.hideBanner(id) }

    func clearRecentNotices() { appBook.removeRecent() }

    /// Swipe to remove one recent notice of the inbox.
    func removeRecentNotice(_ id: String) { appBook.removeRecent(id) }

    func toggleInbox() { inboxPresented.toggle() }

    // MARK: System notifications

    /// Identifier of a notification button.
    nonisolated static func systemActionIdentifier(_ actionId: String) -> String { "fondation.notice.action.\(actionId)" }
    /// `userInfo` key of the notice id.
    nonisolated static let appNoticeKey = "appNoticeId"

    /// How a notification of this app shows while the app is in front: actionable notices only
    /// go to the list (the in-app banner speaks). nil: not an actionable notice.
    /// The notice id of a system notification, nil for the app's other notifications.
    nonisolated static func noticeId(_ userInfo: [AnyHashable: Any]) -> String? { userInfo[appNoticeKey] as? String }

    nonisolated static func foregroundPresentation(_ userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions? {
        userInfo[appNoticeKey] == nil ? nil : [.list]
    }

    /// Answers a system notification. Returns false when it is not an actionable notice
    /// (the app's own handling goes on).
    @discardableResult
    func handleSystemResponse(actionIdentifier: String, noticeId: String?) async -> Bool {
        guard let id = noticeId else { return false }
        let prefix = Self.systemActionIdentifier("")
        if actionIdentifier.hasPrefix(prefix) {
            let action = String(actionIdentifier.dropFirst(prefix.count))
            // Always allow is never a notification button (anyone can click a banner, a remote
            // viewer included): only in the app, after the owner confirms.
            if action == AppNoticeAction.alwaysAllow.id {
                #if os(macOS)
                NSApp?.activate(ignoringOtherApps: true)
                #endif
                inboxPresented = true
                return true
            }
            if appBook.notice(id) == nil {
                earlyAnswers[id] = action
            } else {
                await perform(action, on: id)
            }
            return true
        }
        if actionIdentifier == UNNotificationDismissActionIdentifier { return true }
        // A plain click: the app comes to the front with the inbox open.
        #if os(macOS)
        NSApp?.activate(ignoringOtherApps: true)
        #endif
        inboxPresented = true
        return true
    }

    // MARK: Private

    private func finish(_ id: String) {
        appHandlers[id] = nil
        answerErrors[id] = nil
        appDelivery?.withdraw(ids: [id])
        scheduleNoticeExpiry()
    }

    private func record(_ n: AppNotice) -> NoticeRecord? {
        NoticeRecord(key: n.id, occurrence: nil, category: n.kind == .runFailed ? .failed : .approval,
                     priority: .high, title: n.title, body: n.body, threadId: n.threadId, projectId: nil,
                     firstAt: n.createdAt, lastAt: n.createdAt)
    }

    private func scheduleNoticeExpiry() {
        appExpiryTask?.cancel()
        guard let next = appBook.nextExpiry else { return }
        let delay = max(0.05, next.timeIntervalSince(now()))
        appExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            let gone = self.appBook.expire(now: self.now())
            for id in gone { self.finish(id) }
            self.scheduleNoticeExpiry()
        }
    }
}

// MARK: - System delivery

/// System notifications with buttons, through UNUserNotificationCenter, on both platforms.
/// The notification id is the notice id: answering anywhere withdraws it.
@MainActor
public final class SystemAppNoticeDelivery: AppNoticeDelivery {
    public static let thread = "fondation.notices"
    private var registered = false

    public init() {}

    /// Registers one category per kind, keeping the categories the app registered already.
    public func registerCategories() {
        guard !registered else { return }
        registered = true
        Task { @MainActor in
            let ours = Self.categories
            let center = UNUserNotificationCenter.current()
            let existing = await center.notificationCategories()
            var merged = Dictionary(existing.map { ($0.identifier, $0) }, uniquingKeysWith: { a, _ in a })
            for c in ours { merged[c.identifier] = c }
            center.setNotificationCategories(Set(merged.values))
        }
    }

    /// One category per kind. An app that sets its categories wholesale adds these.
    public static var categories: Set<UNNotificationCategory> {
        Set(AppNoticeKind.allCases.map { kind in
            UNNotificationCategory(identifier: kind.categoryIdentifier,
                                   actions: systemActions(kind).map(systemAction),
                                   intentIdentifiers: [], options: [])
        })
    }

    /// Buttons of a kind's system notification: its standard actions without Always allow,
    /// which is only offered in the app (after the owner confirms).
    nonisolated static func systemActions(_ kind: AppNoticeKind) -> [AppNoticeAction] {
        kind.standardActions.filter { $0.id != AppNoticeAction.alwaysAllow.id }
    }

    static func systemAction(_ a: AppNoticeAction) -> UNNotificationAction {
        let options: UNNotificationActionOptions
        switch a.role {
        // Answering from the lock screen needs the device unlocked.
        case .primary: options = [.authenticationRequired]
        case .destructive: options = [.destructive, .authenticationRequired]
        case .secondary: options = [.foreground, .authenticationRequired]
        }
        return UNNotificationAction(identifier: NoticeCenter.systemActionIdentifier(a.id), title: a.title, options: options)
    }

    public func deliver(_ n: AppNotice) {
        registerCategories()
        Task {
            let center = UNUserNotificationCenter.current()
            if await center.notificationSettings().authorizationStatus == .notDetermined {
                _ = await FondationLog.attempt(.notifications, "notice.request_authorization") {
                    try await center.requestAuthorization(options: [.alert, .sound, .badge])
                }
            }
            let c = UNMutableNotificationContent()
            c.title = n.title
            c.body = [n.source, n.body].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ". ")
            c.sound = .default
            c.threadIdentifier = Self.thread
            c.categoryIdentifier = n.kind.categoryIdentifier
            c.userInfo = [NoticeCenter.appNoticeKey: n.id]
            if n.needsAnswer { c.interruptionLevel = .timeSensitive }
            let request = UNNotificationRequest(identifier: n.id, content: c, trigger: nil)
            await FondationLog.attempt(.notifications, "notice.deliver") { try await center.add(request) }
        }
    }

    public func withdraw(ids: [String]) {
        guard !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }
}
