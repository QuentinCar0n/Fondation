import AppKit
import CoreGraphics
import FondationKit
import Observation
import UserNotifications

/// Routes the Mac's thread, pull request and app notices through `NoticeCenter` (FondationKit,
/// design/notifications/inventory.md): one decision for the in-app banner above the composer,
/// the system notification, the sound and the Dock badge. Replaces the old per-surface rules
/// (a toast per state change, a system alert per change, no dedupe).
///
/// Réglage « Thread notifications » (Off / Notifications only / Sound only / Notifications with
/// sound) : il décide de l'alerte système et du son ; « In-app notifications » décide des bannières.
@MainActor
final class ThreadNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ThreadNotifier()
    private weak var store: FondationStoreViewModel?
    private var watcher = NoticeThreadWatcher()
    private var prWatcher = NoticePullRequestWatcher()
    private var started = false
    private let deliverer = SystemNoticeDeliverer()
    private var prTask: Task<Void, Never>?

    /// User idle for longer than this: the Mac counts as away (the phone may alert instead).
    private static let idleAway: TimeInterval = 120

    func start(_ store: FondationStoreViewModel) {
        guard !started else { return }
        started = true
        self.store = store
        configureCenter(store)
        _ = watcher.update(Self.states(store))
        reconcile()
        track()
        trackSelection()
        NoticePresenceSync.shared.start(platform: "macos") { [weak store] in store?.isConnected == true ? store?.baseURL : nil }
        MacMainChat.start(store) // #28
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appStateChanged() }
            }
        }
        startPullRequests(store)
    }

    private func configureCenter(_ store: FondationStoreViewModel) {
        let center = NoticeCenter.shared
        UNUserNotificationCenter.current().delegate = self
        deliverer.badgeEnabled = { UserDefaults.standard.object(forKey: Pref.notifyDockBadge) as? Bool ?? true }
        center.deliverer = deliverer
        center.appActive = { NSApp.isActive && Self.idleSeconds() < Self.idleAway }
        center.viewingThreadId = { [weak store] in store?.selectedThreadId }
        center.preferences = { Self.preferences() }
        center.openThread = { [weak store] id in
            NSApp.activate(ignoringOtherApps: true)
            store?.openChat(id)
        }
        deliverer.setBadge(center.unreadCount)
    }

    static func idleSeconds() -> TimeInterval {
        guard let any = CGEventType(rawValue: UInt32.max) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    /// Mac preferences: the mode picks system alert and sound; categories from Settings > Notifications.
    static func preferences() -> NoticePreferences {
        let d = UserDefaults.standard
        let mode = d.string(forKey: Pref.threadNotifications) ?? "off"
        var enabled: [NoticeSetting: Bool] = [:]
        for s in NoticeSetting.allCases { enabled[s] = d.object(forKey: Pref.notifyCategory(s)) as? Bool ?? s.defaultEnabled }
        return NoticePreferences(enabled: enabled, system: showsBanner(mode), sound: playsSound(mode),
                                 inApp: d.object(forKey: Pref.inAppNotifications) as? Bool ?? true)
    }

    static func showsBanner(_ mode: String) -> Bool { mode == "notifications" || mode == "notifications-and-sound" }
    static func playsSound(_ mode: String) -> Bool { mode == "sound" || mode == "notifications-and-sound" }

    // MARK: Threads

    private static func states(_ store: FondationStoreViewModel) -> [NoticeThreadState] {
        (store.shell?.activeThreads ?? []).map(NoticeThreadState.init)
    }

    private func track() {
        guard let store else { return }
        withObservationTracking {
            _ = store.shell?.activeThreads.map { ($0.runState, $0.pendingApprovals) }
            _ = store.archivedThreadIds
        } onChange: { [weak self] in
            Task { @MainActor in self?.diff(); self?.track() }
        }
    }

    private func diff() {
        guard let store else { return }
        let change = watcher.update(Self.states(store))
        for key in change.resolved { NoticeCenter.shared.resolve(key: key) }
        reconcile()
        guard !change.drafts.isEmpty else { return }
        let bots = store.bots
        Task {
            // Before alerting, learn whether the user is on another device right now.
            if !NoticeCenter.shared.appActive() { await NoticePresenceSync.shared.refreshIfStale() }
            for d in change.drafts {
                // A proactive bot's quiet check stays silent; its own message notifies as "✦ <bot>".
                guard let shaped = await BotProactiveStore.shared.shape(d, bots: bots, store: store) else { continue }
                NoticeCenter.shared.submit(Self.botTitled(shaped, bots: bots))
            }
        }
    }

    /// Requests answered elsewhere or before this launch leave the bell, and the notices of archived
    /// threads leave the badge (same rule as the iPhone).
    /// Only with a loaded list: before the first shell every thread would look gone.
    private func reconcile() {
        guard let store, store.shell != nil else { return }
        NoticeCenter.shared.reconcile(Self.states(store), archived: store.archivedThreadIds)
    }

    /// A card in a bot's home thread: "<bot name> needs you" (FStatus word) instead of the thread title.
    static func botTitled(_ draft: NoticeDraft, bots: [Bot]) -> NoticeDraft {
        guard draft.category == .approval, let threadId = draft.threadId,
              let bot = bots.first(where: { $0.homeThreadId == threadId }) else { return draft }
        var d = draft
        d.title = FondationBotText.approvalTitle(botName: BotFace.titled(bot))
        return d
    }

    /// The thread on screen is read: clear its notices here and on the other devices.
    private func trackSelection() {
        guard let store else { return }
        withObservationTracking {
            _ = store.selectedThreadId
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.selectionChanged()
                self?.trackSelection()
            }
        }
    }

    private func selectionChanged() {
        if NSApp.isActive, let id = NoticeCenter.shared.threadOnScreen { NoticeCenter.shared.markThreadReadLocally(id) }
        Task { await NoticePresenceSync.shared.report() }
    }

    private func appStateChanged() {
        if NSApp.isActive, let id = NoticeCenter.shared.threadOnScreen { NoticeCenter.shared.markThreadReadLocally(id) }
        Task { await NoticePresenceSync.shared.report() }
    }

    // MARK: Pull requests

    /// CI and review changes on the user's pull requests, read from the daemon's cached list
    /// every 5 minutes (no extra `gh` calls: `fresh: false`). The notices of a pull request closed
    /// since then leave the badge: only the unread ones missing from the list are read one by one.
    private func startPullRequests(_ store: FondationStoreViewModel) {
        prTask?.cancel()
        prTask = Task { [weak self, weak store] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                guard let store else { return }
                if store.isConnected,
                   let (list, _) = try? await store.fetchMobilePullRequestsCached(state: "open", limit: 30, fresh: false) {
                    let states = list.items.map { NoticePullRequestState($0, viewer: list.viewer) }
                    let drafts = self?.prWatcher.update(states) ?? []
                    for d in drafts { NoticeCenter.shared.submit(d) }
                    await NoticeCenter.shared.clearClosedPullRequests(open: states) { [weak store] project, number in
                        try? await store?.fetchMobilePullRequestDetail(projectId: project, number: number).state
                    }
                }
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // [notices] Actionable notices: the in-app banner speaks while the app is in front.
        if let options = NoticeCenter.foregroundPresentation(notification.request.content.userInfo) { return options }
        // NoticeCenter only posts system notifications while the app is in the background.
        return [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        // [notices] Approve / Deny / Allow on an actionable notice: answered once, everywhere.
        if await NoticeCenter.shared.handleSystemResponse(actionIdentifier: response.actionIdentifier,
                                                          noticeId: NoticeCenter.noticeId(info)) { return }
        let key = info["noticeKey"] as? String
        let thread = info["threadId"] as? String
        await MainActor.run {
            if let key { NoticeCenter.shared.setRead(key, true) }
            if let thread { NoticeCenter.shared.openThread(thread) }
        }
    }
}
