import Foundation

// One notification model for every surface of the Mac and iOS apps (design/notifications/inventory.md).
//
// A source (thread watcher, PR watcher, computer health, an error in the app) builds a `NoticeDraft`
// and submits it. `NoticeEngine` decides which surfaces it reaches: the history, an in-app banner,
// a system notification, a sound, a haptic, the badge. The engine is a pure value type, so every
// rule below is covered by unit tests:
//
// - dedupe: the same event (same key and occurrence) is never delivered twice;
// - coalescing: a repeat of the same key while it is still open, or inside the category window,
//   updates the existing notice (count + 1) instead of alerting again;
// - rate limiting: at most a few system alerts per category and overall per minute;
// - auto-expiry: banners leave after a per-category lifetime; open notices (approval, question)
//   stay until resolved;
// - persistent dismissal: a key or a whole thread can be silenced until a date or for good;
// - the thread on screen never notifies; a thread read on another device clears here;
// - when the app is in the background and another device is active, this device stays quiet.

// MARK: - Categories and settings

/// What a notice is about. Each category belongs to one user-facing setting.
public enum NoticeCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case turnFinished, approval, question, expired, failed, limit, error, pullRequest, hostHealth, info

    public var id: String { rawValue }

    public var setting: NoticeSetting? {
        switch self {
        case .turnFinished: return .turnFinished
        case .approval, .question, .expired: return .needsApproval
        case .failed, .limit, .error: return .errors
        case .pullRequest: return .pullRequests
        case .hostHealth: return .hostHealth
        case .info: return nil
        }
    }

    public var defaultPriority: NoticePriority {
        switch self {
        case .approval, .question: return .high
        case .failed: return .high
        case .turnFinished, .expired, .limit, .error, .pullRequest, .hostHealth: return .normal
        case .info: return .low
        }
    }

    public var systemImage: String {
        switch self {
        case .turnFinished: return "checkmark.circle.fill"
        case .approval: return "hand.raised.fill"
        case .question: return "questionmark.bubble.fill"
        case .expired, .limit: return "clock.fill"
        case .failed: return "xmark.octagon.fill"
        case .error: return "exclamationmark.circle.fill"
        case .pullRequest: return "arrow.triangle.pull"
        case .hostHealth: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    /// Label in the history and in the settings.
    public var label: String {
        switch self {
        case .turnFinished: return "Turn finished"
        case .approval: return "Approval needed"
        case .question: return "Question"
        case .expired: return "Request expired"
        case .failed: return "Turn failed"
        case .limit: return "Usage limit"
        case .error: return "Error"
        case .pullRequest: return "Pull request"
        case .hostHealth: return "Computer health"
        case .info: return "Information"
        }
    }

    /// Notices that stay open until the condition clears (the request is answered).
    public var staysOpen: Bool { self == .approval || self == .question }
}

/// One toggle of the Notifications settings page.
public enum NoticeSetting: String, Codable, CaseIterable, Sendable, Identifiable {
    case turnFinished, needsApproval, errors, pullRequests, hostHealth

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .turnFinished: return "Turn finished"
        case .needsApproval: return "Needs approval or an answer"
        case .errors: return "Errors and failed turns"
        case .pullRequests: return "Pull request and CI updates"
        case .hostHealth: return "Computer health"
        }
    }

    public var detail: String {
        switch self {
        case .turnFinished: return "A chat finished its turn."
        case .needsApproval: return "A chat waits for an approval or for your answer."
        case .errors: return "A turn failed, or a usage limit paused it."
        case .pullRequests: return "Checks failed or passed, or a review came in on your pull requests."
        case .hostHealth: return "The computer is low on memory or disk."
        }
    }

    public var systemImage: String {
        switch self {
        case .turnFinished: return "checkmark.circle"
        case .needsApproval: return "hand.raised"
        case .errors: return "xmark.octagon"
        case .pullRequests: return "arrow.triangle.pull"
        case .hostHealth: return "exclamationmark.triangle"
        }
    }

    public var defaultEnabled: Bool { true }
}

public enum NoticePriority: Int, Codable, Comparable, Sendable {
    case low = 0, normal, high, critical
    public static func < (a: NoticePriority, b: NoticePriority) -> Bool { a.rawValue < b.rawValue }
}

/// Where a notice can appear.
public enum NoticeSurface: String, Codable, Sendable, Hashable {
    case history, banner, system, sound, haptic, badge
}

// MARK: - Notice

/// What a source submits.
public struct NoticeDraft: Equatable, Sendable {
    /// Dedupe key: one notice per key (for example `attention:<thread>`).
    public var key: String
    /// The event behind this submission (for example the run id). The same key and occurrence
    /// submitted twice is the same event: it is dropped.
    public var occurrence: String?
    public var category: NoticeCategory
    public var priority: NoticePriority
    public var title: String
    public var body: String
    public var threadId: String?
    public var projectId: String?
    /// The chat a sub-agent works for: that chat shows the request itself.
    public var parentThreadId: String?

    public init(key: String, occurrence: String? = nil, category: NoticeCategory, priority: NoticePriority? = nil,
                title: String, body: String = "", threadId: String? = nil, projectId: String? = nil,
                parentThreadId: String? = nil) {
        self.parentThreadId = parentThreadId
        self.key = key
        self.occurrence = occurrence
        self.category = category
        self.priority = priority ?? category.defaultPriority
        self.title = title
        self.body = body
        self.threadId = threadId
        self.projectId = projectId
    }
}

/// A notice as kept in the history and shown in banners.
public struct NoticeRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String { key }
    public var key: String
    public var occurrence: String?
    public var category: NoticeCategory
    public var priority: NoticePriority
    public var title: String
    public var body: String
    public var threadId: String?
    public var projectId: String?
    public var firstAt: Date
    public var lastAt: Date
    /// How many times the event repeated while coalesced into this notice.
    public var count: Int
    public var read: Bool
    /// The condition cleared (request answered, thread running again).
    public var resolved: Bool

    public init(key: String, occurrence: String?, category: NoticeCategory, priority: NoticePriority, title: String,
                body: String, threadId: String?, projectId: String?, firstAt: Date, lastAt: Date, count: Int = 1,
                read: Bool = false, resolved: Bool = false) {
        self.key = key
        self.occurrence = occurrence
        self.category = category
        self.priority = priority
        self.title = title
        self.body = body
        self.threadId = threadId
        self.projectId = projectId
        self.firstAt = firstAt
        self.lastAt = lastAt
        self.count = count
        self.read = read
        self.resolved = resolved
    }

    /// "Thread failed (3)" style title when the event repeated.
    public var displayTitle: String { count > 1 ? "\(title) (\(count))" : title }
}

/// A banner on screen: the record plus when it leaves.
public struct NoticeBannerItem: Equatable, Sendable, Identifiable {
    public var id: String { record.key }
    public var record: NoticeRecord
    /// nil: stays until resolved or dismissed.
    public var expiresAt: Date?
}

// MARK: - Preferences and context

public struct NoticePreferences: Equatable, Sendable {
    public var enabled: [NoticeSetting: Bool]
    /// System notifications (banners in Notification Center / lock screen).
    public var system: Bool
    /// Sound with system notifications.
    public var sound: Bool
    /// In-app banners.
    public var inApp: Bool
    public var mutedThreads: Set<String>
    public var mutedProjects: Set<String>
    /// Finer switches inside a setting (iOS keeps "Questions" apart from "Approval requests").
    public var disabledCategories: Set<NoticeCategory>
    /// Categories a push from the machine delivers while the app is in the background (iOS with
    /// push to mobile on): the local watcher records them without a second system alert.
    public var remoteCategories: Set<NoticeCategory> = []

    public init(enabled: [NoticeSetting: Bool] = [:], system: Bool = true, sound: Bool = true, inApp: Bool = true,
                mutedThreads: Set<String> = [], mutedProjects: Set<String> = [], disabledCategories: Set<NoticeCategory> = []) {
        self.enabled = enabled
        self.disabledCategories = disabledCategories
        self.system = system
        self.sound = sound
        self.inApp = inApp
        self.mutedThreads = mutedThreads
        self.mutedProjects = mutedProjects
    }

    public static let `default` = NoticePreferences()

    public func allows(_ c: NoticeCategory) -> Bool {
        if disabledCategories.contains(c) { return false }
        guard let s = c.setting else { return true }
        return enabled[s] ?? s.defaultEnabled
    }

    public func isMuted(thread: String?, project: String?) -> Bool {
        (thread.map(mutedThreads.contains) ?? false) || (project.map(mutedProjects.contains) ?? false)
    }
}

/// Another device of the user, as the daemon last saw it.
public struct NoticePeer: Codable, Equatable, Sendable {
    public var deviceId: String
    public var platform: String
    public var active: Bool
    public var viewingThreadId: String?

    public init(deviceId: String, platform: String, active: Bool, viewingThreadId: String? = nil) {
        self.deviceId = deviceId
        self.platform = platform
        self.active = active
        self.viewingThreadId = viewingThreadId
    }
}

/// What the device knows at the moment of the decision.
public struct NoticeContext: Equatable, Sendable {
    /// The app is in the foreground and the user is there (Mac: frontmost and not idle).
    public var appActive: Bool
    /// The thread on screen in this app.
    public var viewingThreadId: String?
    /// The thread on screen is the main chat (#28), which itself says what happens in the others.
    public var viewingMainChat: Bool
    /// Other devices of the user.
    public var peers: [NoticePeer]
    /// Quiet hours: system notifications arrive without sound.
    public var quiet: Bool

    public init(appActive: Bool, viewingThreadId: String? = nil, viewingMainChat: Bool = false, peers: [NoticePeer] = [],
                quiet: Bool = false) {
        self.appActive = appActive
        self.viewingThreadId = viewingThreadId
        self.viewingMainChat = viewingMainChat
        self.peers = peers
        self.quiet = quiet
    }

    public var peerActive: Bool { peers.contains { $0.active } }
}

/// Why a submission reached the surfaces it did.
public enum NoticeReason: String, Codable, Sendable {
    case delivered, duplicate, viewingThread, coalesced, dismissed, disabled, muted, peerActive, rateLimited
    /// In the background, a push from the machine brings this alert: history and badge only here.
    case remotePush
}

public struct NoticeDecision: Equatable, Sendable {
    public var surfaces: Set<NoticeSurface>
    public var reason: NoticeReason
    public var record: NoticeRecord?

    public init(surfaces: Set<NoticeSurface>, reason: NoticeReason, record: NoticeRecord?) {
        self.surfaces = surfaces
        self.reason = reason
        self.record = record
    }
}

/// A silenced key or thread.
public struct NoticeDismissal: Codable, Equatable, Sendable {
    public enum Scope: String, Codable, Sendable { case key, thread }
    public var scope: Scope
    public var value: String
    /// nil: for good.
    public var until: Date?

    public init(scope: Scope, value: String, until: Date?) {
        self.scope = scope
        self.value = value
        self.until = until
    }

    var storageKey: String { "\(scope.rawValue):\(value)" }
}

// MARK: - Policy

public struct NoticePolicy: Equatable, Sendable {
    public var systemBurstPerCategory = 3
    public var systemBurstOverall = 5
    public var systemBurstWindow: TimeInterval = 60
    public var historyLimit = 200
    public var bannerLimit = 20

    public init() {}

    /// A repeat of the same key inside this window coalesces into the existing notice.
    public func coalesceWindow(_ c: NoticeCategory) -> TimeInterval {
        switch c {
        case .turnFinished, .expired: return 60
        case .approval, .question: return 0 // coalesces while open instead
        case .failed: return 10 * 60
        case .limit, .error: return 5 * 60
        case .pullRequest: return 5 * 60
        case .hostHealth: return 60 * 60
        case .info: return 30
        }
    }

    /// How long an in-app banner stays. nil: until resolved or dismissed.
    public func bannerLifetime(_ c: NoticeCategory) -> TimeInterval? {
        switch c {
        case .approval, .question: return nil
        case .failed: return 20
        case .limit, .error, .expired: return 12
        case .hostHealth: return 12
        case .turnFinished, .pullRequest: return 8
        case .info: return 4
        }
    }
}

// MARK: - Engine

/// Pure decision engine and state (history, banners, dismissals, recent system alerts).
public struct NoticeEngine: Equatable, Sendable {
    public var policy: NoticePolicy
    public private(set) var history: [NoticeRecord]
    public private(set) var banners: [NoticeBannerItem]
    public private(set) var dismissals: [NoticeDismissal]
    /// Recent system alerts, for rate limiting.
    private var systemLog: [SystemAlert]

    private struct SystemAlert: Equatable, Sendable {
        let category: NoticeCategory
        let at: Date
    }

    public init(policy: NoticePolicy = NoticePolicy(), history: [NoticeRecord] = [], dismissals: [NoticeDismissal] = []) {
        self.policy = policy
        // Histories saved before `resolve` marked its notice read: same rule, once.
        self.history = history.map { r in
            var r = r
            if r.resolved { r.read = true }
            return r
        }
        self.banners = []
        self.dismissals = dismissals
        self.systemLog = []
    }

    public var unreadCount: Int { history.filter { !$0.read }.count }

    /// Banners by priority, then newest first.
    public var orderedBanners: [NoticeBannerItem] {
        banners.sorted {
            $0.record.priority != $1.record.priority ? $0.record.priority > $1.record.priority : $0.record.lastAt > $1.record.lastAt
        }
    }

    public func isDismissed(key: String, threadId: String?, now: Date) -> Bool {
        dismissals.contains { d in
            guard d.until.map({ $0 > now }) ?? true else { return false }
            switch d.scope {
            case .key: return d.value == key
            case .thread: return threadId == d.value
            }
        }
    }

    // MARK: Submit

    public mutating func submit(_ d: NoticeDraft, preferences p: NoticePreferences, context c: NoticeContext,
                                now: Date) -> NoticeDecision {
        pruneDismissals(now)
        let index = history.firstIndex { $0.key == d.key }

        // Same event twice (two watchers, a reconnect replaying states): drop it.
        if let i = index, let occ = d.occurrence, history[i].occurrence == occ {
            return NoticeDecision(surfaces: [], reason: .duplicate, record: history[i])
        }

        // The thread is on screen: the user sees it already.
        if c.appActive, let t = d.threadId, c.viewingThreadId == t {
            if let i = index { history[i].read = true }
            return NoticeDecision(surfaces: [], reason: .viewingThread, record: index.map { history[$0] })
        }

        let silenced: NoticeReason? =
            isDismissed(key: d.key, threadId: d.threadId, now: now) ? .dismissed
            : !p.allows(d.category) ? .disabled
            : p.isMuted(thread: d.threadId, project: d.projectId) ? .muted
            : nil

        // Repeat of an open or recent notice: count it, refresh the banner if any, no new alert.
        if let i = index {
            let old = history[i]
            let open = d.category.staysOpen && !old.resolved
            if open || now.timeIntervalSince(old.lastAt) < policy.coalesceWindow(d.category) {
                var r = old
                r.count += 1
                r.lastAt = now
                r.occurrence = d.occurrence
                r.title = d.title
                r.body = d.body
                r.read = silenced != nil
                r.resolved = false
                history.remove(at: i)
                history.insert(r, at: 0)
                var surfaces: Set<NoticeSurface> = [.history]
                if let b = banners.firstIndex(where: { $0.record.key == d.key }) {
                    banners[b].record = r
                    banners[b].expiresAt = policy.bannerLifetime(d.category).map { now.addingTimeInterval($0) }
                    surfaces.insert(.banner)
                }
                return NoticeDecision(surfaces: surfaces, reason: .coalesced, record: r)
            }
        }

        var record = NoticeRecord(key: d.key, occurrence: d.occurrence, category: d.category, priority: d.priority,
                                  title: d.title, body: d.body, threadId: d.threadId, projectId: d.projectId,
                                  firstAt: now, lastAt: now)
        if let i = index {
            // A new occurrence after the window: a fresh notice that keeps the running count.
            record.firstAt = history[i].firstAt
            history.remove(at: i)
        }

        if let silenced {
            // Kept in the history, already read: nothing calls for attention.
            record.read = true
            insertHistory(record)
            return NoticeDecision(surfaces: [.history], reason: silenced, record: record)
        }

        if c.appActive {
            insertHistory(record)
            var surfaces: Set<NoticeSurface> = [.history, .badge]
            let shownInChat = d.parentThreadId != nil && d.parentThreadId == c.viewingThreadId
            if p.inApp, !shownInChat, !(c.viewingMainChat && d.threadId != nil) {
                showBanner(record, now: now)
                surfaces.insert(.banner)
                if record.priority >= .high { surfaces.insert(.haptic) }
            }
            return NoticeDecision(surfaces: surfaces, reason: .delivered, record: record)
        }

        if c.peerActive {
            // The user is on another device: it shows the notice there. When that device has
            // this very thread on screen, the user saw it: no unread mark here either.
            if let t = d.threadId, c.peers.contains(where: { $0.active && $0.viewingThreadId == t }) { record.read = true }
            insertHistory(record)
            return NoticeDecision(surfaces: [.history, .badge], reason: .peerActive, record: record)
        }
        if p.remoteCategories.contains(d.category) {
            insertHistory(record)
            return NoticeDecision(surfaces: [.history, .badge], reason: .remotePush, record: record)
        }
        insertHistory(record)
        let wantsSound = p.sound && !c.quiet
        guard p.system || wantsSound else {
            return NoticeDecision(surfaces: [.history, .badge], reason: .delivered, record: record)
        }
        if rateLimited(d.category, now: now) {
            return NoticeDecision(surfaces: [.history, .badge], reason: .rateLimited, record: record)
        }
        systemLog.append(SystemAlert(category: d.category, at: now))
        var surfaces: Set<NoticeSurface> = [.history, .badge]
        if p.system { surfaces.insert(.system) }
        if wantsSound { surfaces.insert(.sound) }
        return NoticeDecision(surfaces: surfaces, reason: .delivered, record: record)
    }

    private func rateLimitedCount(_ c: NoticeCategory?, now: Date) -> Int {
        systemLog.filter { now.timeIntervalSince($0.at) < policy.systemBurstWindow && (c == nil || $0.category == c) }.count
    }

    private mutating func rateLimited(_ c: NoticeCategory, now: Date) -> Bool {
        systemLog.removeAll { now.timeIntervalSince($0.at) >= policy.systemBurstWindow }
        return rateLimitedCount(c, now: now) >= policy.systemBurstPerCategory
            || rateLimitedCount(nil, now: now) >= policy.systemBurstOverall
    }

    private mutating func insertHistory(_ r: NoticeRecord) {
        history.removeAll { $0.key == r.key }
        history.insert(r, at: 0)
        if history.count > policy.historyLimit { history.removeLast(history.count - policy.historyLimit) }
    }

    private mutating func showBanner(_ r: NoticeRecord, now: Date) {
        banners.removeAll { $0.record.key == r.key }
        banners.append(NoticeBannerItem(record: r, expiresAt: policy.bannerLifetime(r.category).map { now.addingTimeInterval($0) }))
        if banners.count > policy.bannerLimit {
            // Drop the least important, oldest banners first.
            let keep = Set(orderedBanners.prefix(policy.bannerLimit).map(\.record.key))
            banners.removeAll { !keep.contains($0.record.key) }
        }
    }

    private mutating func pruneDismissals(_ now: Date) {
        dismissals.removeAll { d in d.until.map { $0 <= now } ?? false }
    }

    // MARK: Lifecycle

    /// Removes the banners whose lifetime ended. Returns their keys.
    @discardableResult
    public mutating func expire(now: Date) -> [String] {
        let gone = banners.filter { $0.expiresAt.map { $0 <= now } ?? false }.map(\.record.key)
        if !gone.isEmpty { banners.removeAll { gone.contains($0.record.key) } }
        return gone
    }

    /// Next banner expiry, to schedule the next `expire`.
    public var nextExpiry: Date? { banners.compactMap(\.expiresAt).min() }

    /// The condition behind the notice cleared: it is read too, there is nothing left to look at
    /// (the badge counted every answered request for good). Returns true when something changed.
    @discardableResult
    public mutating func resolve(key: String) -> Bool {
        var changed = false
        if let i = history.firstIndex(where: { $0.key == key }), !history[i].resolved {
            history[i].resolved = true
            history[i].read = true
            changed = true
        }
        let before = banners.count
        banners.removeAll { $0.record.key == key }
        return changed || banners.count != before
    }

    /// Closes a banner. With a dismissal, the key or thread stays silent until it ends.
    public mutating func dismissBanner(key: String, dismissal: NoticeDismissal? = nil) {
        banners.removeAll { $0.record.key == key }
        if let i = history.firstIndex(where: { $0.key == key }) { history[i].read = true }
        if let dismissal {
            dismissals.removeAll { $0.storageKey == dismissal.storageKey }
            dismissals.append(dismissal)
        }
    }

    public mutating func removeDismissal(scope: NoticeDismissal.Scope, value: String) {
        dismissals.removeAll { $0.scope == scope && $0.value == value }
    }

    /// The user read the thread (here or on another device). Returns the keys that changed,
    /// so delivered system notifications can be withdrawn.
    @discardableResult
    public mutating func markThreadRead(_ threadId: String, at: Date? = nil) -> [String] {
        var keys: [String] = []
        for i in history.indices where history[i].threadId == threadId {
            // A read older than the notice (read on another device before this event) keeps it.
            if let at, history[i].lastAt > at { continue }
            if !history[i].read { history[i].read = true; keys.append(history[i].key) }
        }
        let bannerKeys = banners.filter { b in
            b.record.threadId == threadId && (at.map { b.record.lastAt <= $0 } ?? true)
        }.map(\.record.key)
        banners.removeAll { bannerKeys.contains($0.record.key) }
        return Array(Set(keys + bannerKeys))
    }

    /// The main chat came on screen: it says what the banners of the other chats say. They stay unread.
    public mutating func mainChatOpened() { banners.removeAll { $0.record.threadId != nil } }

    public mutating func setRead(key: String, _ read: Bool) {
        guard let i = history.firstIndex(where: { $0.key == key }) else { return }
        history[i].read = read
        if read { banners.removeAll { $0.record.key == key } }
    }

    public mutating func markAllRead() {
        for i in history.indices { history[i].read = true }
        banners.removeAll()
    }

    public mutating func remove(key: String) {
        history.removeAll { $0.key == key }
        banners.removeAll { $0.record.key == key }
    }

    public mutating func clearHistory() {
        history.removeAll()
        banners.removeAll()
    }
}
