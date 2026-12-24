import Foundation
import Observation
import UserNotifications
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// The app-wide notification center: one `NoticeEngine`, persisted, observed by the banner host,
// the history list and the badge. Every notice of the Mac and iOS apps goes through `submit`.
// Delivery to the system (UNUserNotificationCenter, sound, haptic, badge) is done by a
// `NoticeDeliverer` the app installs; tests install a recording one.

@MainActor
public protocol NoticeDeliverer: AnyObject {
    /// A system notification (and its sound when `sound`).
    func deliverSystem(_ record: NoticeRecord, sound: Bool)
    /// Sound without a system notification (Mac "Sound only").
    func playSound(_ record: NoticeRecord)
    func haptic(_ record: NoticeRecord)
    /// Removes delivered system notifications by key.
    func withdraw(keys: [String])
    func setBadge(_ count: Int)
}

@MainActor
@Observable
public final class NoticeCenter {
    public static let shared = NoticeCenter()

    public private(set) var engine: NoticeEngine
    /// Other devices, as the presence sync last read them.
    public private(set) var peers: [NoticePeer] = []
    /// How many composer banner hosts are on screen (the fallback host shows only when none is).
    public private(set) var composerHosts = 0

    // Actionable notices (AppNotice.swift, AppNoticeCenter.swift).
    /// Pending and recent actionable notices, and their banners.
    public internal(set) var appBook = AppNoticeBook()
    /// Notices being answered: their buttons show progress.
    public internal(set) var answering: Set<String> = []
    /// Last answer that did not go through, by notice id.
    public internal(set) var answerErrors: [String: String] = [:]
    /// The inbox is open. The bell toggles it; a tap on a system notification opens it.
    public var inboxPresented = false
    /// System notifications with buttons for actionable notices (the app installs one).
    @ObservationIgnored public var appDelivery: AppNoticeDelivery?
    @ObservationIgnored var appHandlers: [String: AppNoticeHandler] = [:]
    @ObservationIgnored var appExpiryTask: Task<Void, Never>?
    /// Answers from a system notification that arrived before the source posted the notice
    /// (cold launch): run as soon as it is posted.
    @ObservationIgnored var earlyAnswers: [String: String] = [:]
    /// Asks the person at the device to confirm a lasting grant (Always allow, a device
    /// approval) before it is sent, with the reason shown. nil: no confirmation (the Mac app
    /// installs Touch ID or the login password, `OwnerAuthentication`).
    @ObservationIgnored public var confirmOwner: (@MainActor (String) async -> Bool)?

    /// App state read at decision time.
    @ObservationIgnored public var appActive: () -> Bool = { true }
    /// The chat open in the app. `threadOnScreen` says whether the person sees it.
    @ObservationIgnored public var viewingThreadId: () -> String? = { nil }
    @ObservationIgnored private var chatCovered = false
    @ObservationIgnored public var quiet: () -> Bool = { false }
    @ObservationIgnored public var preferences: () -> NoticePreferences = { .default }
    @ObservationIgnored public weak var deliverer: NoticeDeliverer?
    /// Opens a thread when the user taps a notice.
    @ObservationIgnored public var openThread: (String) -> Void = { _ in }
    /// Called when the user reads a thread here (the presence sync tells the other devices).
    @ObservationIgnored public var onLocalRead: (String) -> Void = { _ in }
    @ObservationIgnored public var now: () -> Date = Date.init

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let storageKey: String
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    /// Last local read told to the other devices, by thread.
    @ObservationIgnored private var toldRead: [String: Date] = [:]

    public init(defaults: UserDefaults = .standard, storageKey: String = "fondation.notices", policy: NoticePolicy = NoticePolicy()) {
        self.defaults = defaults
        self.storageKey = storageKey
        let history = (defaults.data(forKey: storageKey + ".history")).flatMap { try? JSONDecoder().decode([NoticeRecord].self, from: $0) } ?? []
        let dismissals = (defaults.data(forKey: storageKey + ".dismissals")).flatMap { try? JSONDecoder().decode([NoticeDismissal].self, from: $0) } ?? []
        engine = NoticeEngine(policy: policy, history: history, dismissals: dismissals)
    }

    // MARK: Reading

    public var history: [NoticeRecord] { engine.history }
    public var unreadCount: Int { engine.unreadCount }
    /// Banners in display order: the first is shown, the rest are "+N".
    public var banners: [NoticeBannerItem] { engine.orderedBanners }

    /// The open chat, unless a page covers it: what happens in it is then told as for any other (#28).
    public var threadOnScreen: String? { chatCovered ? nil : viewingThreadId() }

    /// Set by each app: a page, a tab or Settings stands in front of the open chat.
    public func coverChat(_ covered: Bool) {
        guard covered != chatCovered else { return }
        chatCovered = covered
        if appActive(), let thread = threadOnScreen { markThreadReadLocally(thread) }
        Task { await NoticePresenceSync.shared.report() }
    }

    public func context() -> NoticeContext {
        let thread = threadOnScreen
        return NoticeContext(appActive: appActive(), viewingThreadId: thread,
                             viewingMainChat: thread == MainChat.threadId && MainChatCenter.shared.isOn, peers: peers, quiet: quiet())
    }

    // MARK: Submitting

    /// Routes a notice to its surfaces. Returns the decision (for logs and tests).
    /// - Parameter banner: false records the notice without an in-app banner (the caller shows it).
    @discardableResult
    public func submit(_ draft: NoticeDraft, banner: Bool = true) -> NoticeDecision {
        var prefs = preferences()
        if !banner { prefs.inApp = false }
        let decision = engine.submit(draft, preferences: prefs, context: context(), now: now())
        deliver(decision)
        save()
        scheduleExpiry()
        return decision
    }

    private func deliver(_ d: NoticeDecision) {
        guard let r = d.record else { return }
        if d.surfaces.contains(.system) {
            deliverer?.deliverSystem(r, sound: d.surfaces.contains(.sound))
        } else if d.surfaces.contains(.sound) {
            deliverer?.playSound(r)
        }
        // A coalesced repeat delivers nothing new: the notification already shown keeps its place.
        if d.surfaces.contains(.haptic) { deliverer?.haptic(r) }
    }

    /// The condition behind a notice cleared: its banner leaves and its system notification too.
    public func resolve(key: String) {
        guard engine.resolve(key: key) else { return }
        deliverer?.withdraw(keys: [key])
        save()
    }

    /// Clears every open request notice whose thread no longer waits (`staleAttention`), and marks
    /// read the notices of archived threads: they have no row to open any more, so the badge counted
    /// them for good. Both apps call it with each loaded thread list, so the badge, the bell and the
    /// inbox follow the daemon's state. A thread that is only missing from `threads` keeps its
    /// notices: the list may be another computer's, or cut short.
    public func reconcile(_ threads: [NoticeThreadState], archived: Set<String>) {
        for key in NoticeThreadWatcher.staleAttention(open: engine.history, threads: threads) { resolve(key: key) }
        let gone = archived.subtracting(threads.map(\.id))
        let unread = Set(engine.history.compactMap { $0.read ? nil : $0.threadId }).intersection(gone)
        guard !unread.isEmpty else { return }
        deliverer?.withdraw(keys: unread.flatMap { engine.markThreadRead($0) })
        save()
    }

    /// The notices of a closed or merged pull request are read: there is nothing left to do on it,
    /// and the badge counted them until each was opened. `open` is the list of open pull requests
    /// just read. One that is missing from it may only be past its end, so `state` reads each of
    /// those from the daemon (nil: not known, its notice stays).
    public func clearClosedPullRequests(open: [NoticePullRequestState],
                                        state: @MainActor (_ projectId: String, _ number: UInt64) async -> String?) async {
        for pr in NoticePullRequestWatcher.unlisted(engine.history, open: open) {
            guard let s = await state(pr.projectId, pr.number)?.lowercased(), s == "closed" || s == "merged" else { continue }
            resolve(key: pr.key)
        }
    }

    // MARK: User actions

    public func dismissBanner(_ key: String, dismissal: NoticeDismissal? = nil) {
        engine.dismissBanner(key: key, dismissal: dismissal)
        save()
    }

    /// The user opened the thread on this device.
    public func markThreadReadLocally(_ threadId: String) {
        if threadId == MainChat.threadId, MainChatCenter.shared.isOn { engine.mainChatOpened() }
        // Tell the other devices once per new notice, not on every call (iOS checks every 5 s).
        let latest = engine.history.filter { $0.threadId == threadId }.map(\.lastAt).max()
        let keys = engine.markThreadRead(threadId)
        if !keys.isEmpty {
            deliverer?.withdraw(keys: keys)
            save()
        }
        if let latest, latest > (toldRead[threadId] ?? .distantPast) {
            toldRead[threadId] = latest
            onLocalRead(threadId)
        }
    }

    /// Another device read the thread at `at`: clear what this device showed before that.
    public func applyRemoteRead(_ threadId: String, at: Date) {
        let keys = engine.markThreadRead(threadId, at: at)
        guard !keys.isEmpty else { return }
        deliverer?.withdraw(keys: keys)
        save()
    }

    public func setRead(_ key: String, _ read: Bool) {
        engine.setRead(key: key, read)
        if read { deliverer?.withdraw(keys: [key]) }
        save()
    }

    public func markAllRead() {
        let keys = engine.history.filter { !$0.read }.map(\.key)
        engine.markAllRead()
        deliverer?.withdraw(keys: keys)
        save()
    }

    public func remove(_ key: String) {
        engine.remove(key: key)
        deliverer?.withdraw(keys: [key])
        save()
    }

    public func clearHistory() {
        let keys = engine.history.map(\.key)
        engine.clearHistory()
        deliverer?.withdraw(keys: keys)
        save()
    }

    public func open(_ record: NoticeRecord) {
        setRead(record.key, true)
        if let t = record.threadId { openThread(t) }
    }

    public func isDismissed(thread: String) -> Bool {
        engine.isDismissed(key: "", threadId: thread, now: now())
    }

    public func removeDismissal(scope: NoticeDismissal.Scope, value: String) {
        engine.removeDismissal(scope: scope, value: value)
        save()
    }

    /// Applies the badge again (after the badge setting changed).
    public func refreshBadge() { deliverer?.setBadge(engine.unreadCount) }

    // MARK: Presence

    public func setPeers(_ peers: [NoticePeer]) {
        if self.peers != peers { self.peers = peers }
    }

    // MARK: Banner hosts

    public func composerHostAppeared() { composerHosts += 1 }
    public func composerHostDisappeared() { composerHosts = max(0, composerHosts - 1) }

    // MARK: Expiry and storage

    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let next = engine.nextExpiry else { return }
        let delay = max(0.05, next.timeIntervalSince(now()))
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.engine.expire(now: self.now())
            self.scheduleExpiry()
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(engine.history) { defaults.set(d, forKey: storageKey + ".history") }
        if let d = try? JSONEncoder().encode(engine.dismissals) { defaults.set(d, forKey: storageKey + ".dismissals") }
        deliverer?.setBadge(engine.unreadCount)
    }
}

// MARK: - System delivery

/// Delivers through UNUserNotificationCenter on both platforms. The notification identifier is
/// the notice key: a repeat replaces the delivered notification instead of stacking a new one,
/// and reading the thread removes it.
@MainActor
public final class SystemNoticeDeliverer: NoticeDeliverer {
    /// Notification category for actions (Approve / Deny / Reply on iOS).
    public var categoryIdentifier: (NoticeRecord) -> String = { "fondation.\($0.category.rawValue)" }
    /// Sound for sound-only delivery and in-app chimes.
    public var soundName = "Glass"
    /// Whether the app shows the badge (Mac Dock, iOS icon).
    public var badgeEnabled: () -> Bool = { true }
    /// More `userInfo` for one notice (iOS: the bot card a notification answers).
    public var extraInfo: (NoticeRecord) -> [String: String] = { _ in [:] }

    public init() {}

    public func deliverSystem(_ r: NoticeRecord, sound: Bool) {
        let c = UNMutableNotificationContent()
        c.title = r.title
        c.body = r.count > 1 ? "\(r.body) (\(r.count) times)" : r.body
        c.threadIdentifier = r.threadId ?? r.category.rawValue
        c.categoryIdentifier = categoryIdentifier(r)
        var info: [String: String] = ["noticeKey": r.key]
        if let t = r.threadId { info["threadId"] = t }
        info.merge(extraInfo(r)) { current, _ in current }
        c.userInfo = info
        if sound { c.sound = .default }
        c.interruptionLevel = r.priority >= .high && r.category.staysOpen ? .timeSensitive : sound ? .active : .passive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: r.key, content: c, trigger: nil)) { error in
            // Never the text: a notification the system refused is otherwise silent.
            if let error { AccountRelayTunnel.appendDiagnostic("[notice] system add failed: \(error.localizedDescription)") }
        }
    }

    public func playSound(_ r: NoticeRecord) {
        #if os(macOS)
        NSSound(named: soundName)?.play()
        #endif
    }

    public func haptic(_ r: NoticeRecord) {
        #if os(iOS)
        if r.category == .failed || r.category == .error { Haptics.error() } else { Haptics.warning() }
        #endif
    }

    public func withdraw(keys: [String]) {
        guard !keys.isEmpty else { return }
        let c = UNUserNotificationCenter.current()
        c.removeDeliveredNotifications(withIdentifiers: keys)
        c.removePendingNotificationRequests(withIdentifiers: keys)
    }

    public func setBadge(_ count: Int) {
        let n = badgeEnabled() ? count : 0
        #if os(macOS)
        NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
        #else
        UNUserNotificationCenter.current().setBadgeCount(n)
        #endif
    }
}
