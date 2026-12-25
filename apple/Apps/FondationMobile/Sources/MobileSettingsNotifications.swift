import SwiftUI
import UserNotifications
import BackgroundTasks
import FondationKit
import FondationWidgetCore

// « Notifications » iOS . Fondation produit les alertes sur l'appareil : MSNotifier suit l'état des
// fils de l'environnement connecté et poste une notification locale (UNUserNotificationCenter)
// quand un fil attend une réponse, échoue ou, si « Only when a thread needs you » est coupé, termine.
// Live Activities : the app les pousse par le relais Connect ; ici MSTurnActivity les démarre et les met
// à jour sur l'iPhone tant que l'app reçoit l'activité (tunnel ou chemin direct), sans clé APNs.
// [notices] Réglages fins sur l'appareil (MobileNotificationPrefs, MobileNoticeCenter.swift) :
// interrupteurs par événement, heures calmes, projets et fils en sourdine, historique. Notifications
// actionnables : Approve / Deny d'une approbation, Reply à une question ou à un fil terminé. En
// arrière-plan : ~30 s de suivi après la mise en veille, puis BGAppRefreshTask quand iOS le permet.

@MainActor
final class MSNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MSNotifier()
    nonisolated static let refreshTaskId = "com.ultra.fondation.mobile.notify-refresh"
    private static let lastKey = "fondation.mobile.notify.lastStates"
    private var task: Task<Void, Never>?
    private weak var store: FondationStoreViewModel?
    /// [notices] Shared thread watcher (FondationKit NoticeSources): its kinds persist across launches.
    private var watcher = NoticeThreadWatcher(last: (UserDefaults.standard.dictionary(forKey: lastKey) as? [String: String]) ?? [:])
    private var prWatcher = NoticePullRequestWatcher()
    private var lastPRCheck: Date?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let deliverer = SystemNoticeDeliverer()
    /// [push] A notification tapped before the store was ready (cold launch from a push).
    private var pendingTap: (action: String, key: String?, threadId: String?, requestId: String?, text: String?)?
    /// [push] Last registration body sent to the machine, to skip identical writes.
    private var lastRegistration: Data?

    private enum Category {
        static let approval = "fondation.approval"
        /// [bots] A bot's card: "Allow" (the rest of the task) and "Not now" ([CORE-1]).
        static let botApproval = "fondation.approval.bot"
        /// A request longer than its notification: Open and Not now.
        static let openApproval = "fondation.approval.open"
        static let question = "fondation.question"
        /// Which saved item to use (#2): its card takes no text, so no Reply.
        static let secretQuestion = "fondation.question.secret"
        /// The use of a saved password (#2): once or not now, never more from a notification.
        static let secretApproval = "fondation.approval.secret"
        /// A locked password manager (#2): "Not now" only, the unlock needs the person at the Mac.
        static let unlockApproval = "fondation.approval.unlock"
        static let finished = "fondation.finished"
        static let failed = "fondation.failed"
        static let host = "fondation.host"
        static let info = "fondation.info"
    }

    private enum Action {
        static let approve = "fondation.approve"
        static let deny = "fondation.deny"
        /// Opens the chat with the request.
        static let open = "fondation.open"
        /// [IOS-3] Third button of a thread approval: approve_session.
        static let approveSession = "fondation.approveSession"
        /// [NOT-2] Failed turn: the daemon runs it again.
        static let retry = "fondation.retryTurn"
        static let reply = "fondation.reply"
        static let read = "fondation.markRead"
    }

    /// Lancé au démarrage de l'app et quand le réglage change. Le suivi tourne toujours (historique
    /// dans l'app) ; les notifications système dépendent des réglages. [notices] Every notice goes
    /// through NoticeCenter: dedupe, coalescing, rate limit, current thread, other device active.
    func start(_ store: FondationStoreViewModel) {
        self.store = store
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // [notices] Also the buttons of actionable notices (device approvals, remote desktop).
        center.setNotificationCategories(Self.categories.union(SystemAppNoticeDelivery.categories))
        configureNoticeCenter(store)
        MobileApprovalOutbox.shared.start(store) // [IOS-3] answers from notifications waiting for the Mac
        NoticePresenceSync.shared.start(platform: "ios") { [weak store] in store?.isConnected == true ? store?.baseURL : nil }
        MobileMainChat.start(store) // #28
        MSPush.shared.start()
        if let tap = pendingTap {
            pendingTap = nil
            Task { [weak self] in
                // Let the navigation stack appear before opening the thread.
                try? await Task.sleep(for: .milliseconds(600))
                await self?.handle(action: tap.action, key: tap.key, threadId: tap.threadId, requestId: tap.requestId, text: tap.text)
            }
        }
        // [bots] Today feeds of every bot, so a proactive bot's finished turn is told apart.
        BotProactiveStore.shared.startPolling(store: store)
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check(store)
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func configureNoticeCenter(_ store: FondationStoreViewModel) {
        let nc = NoticeCenter.shared
        deliverer.categoryIdentifier = { r in
            switch r.category {
            case .approval:
                let request = MSNotificationActions.requestId(occurrence: r.occurrence)
                if SecretApprovalID.isUnlock(request) { return Category.unlockApproval }
                if SecretApprovalID.matches(request) { return Category.secretApproval }
                if MobileApprovalRichInfo.userInfo(r)[ApprovalNotificationPayload.wholeKey] == nil { return Category.openApproval }
                return r.occurrence?.hasPrefix(FondationBotNotice.cardOccurrence("")) == true ? Category.botApproval : Category.approval
            case .question: return MSNotificationActions.isSecretQuestion(occurrence: r.occurrence) ? Category.secretQuestion : Category.question
            case .turnFinished, .expired: return Category.finished
            case .failed, .limit, .error: return Category.failed
            case .hostHealth: return Category.host
            case .pullRequest, .info: return Category.info
            }
        }
        deliverer.extraInfo = { r in
            // [bots] the card a notification answers; other threads: the approval request it shows.
            MobileBotActivity.userInfo(r).merging(MSNotificationActions.approvalUserInfo(r)) { bot, _ in bot }
                .merging(MobileApprovalRichInfo.userInfo(r)) { current, _ in current } // [IOS-3] rich preview
        }
        nc.deliverer = deliverer
        nc.appActive = { UIApplication.shared.applicationState == .active }
        nc.viewingThreadId = { [weak store] in store?.selectedThreadId }
        nc.quiet = { MobileNotificationPrefs.inQuietHours() }
        nc.preferences = {
            var p = MobileNotificationPrefs.noticePreferences()
            // [push] The machine pushes thread alerts to this phone: in the background they come
            // by push only, never twice.
            if MSPush.shared.reachable && NoticePresenceSync.shared.remotePush {
                p.remoteCategories = [.approval, .question, .failed, .turnFinished, .error]
            }
            return p
        }
        nc.openThread = { id in NotificationCenter.default.post(name: .mobileB2PushThread, object: id) }
        nc.refreshBadge()
    }

    private static var categories: Set<UNNotificationCategory> {
        // [IOS-3] [CORE-1] One verb set: "Allow" is once for a thread command and the rest of the
        // task for a bot (as "Go" was); "Not now" declines. Same action ids as before.
        func verb(_ id: String, _ v: ApprovalVerb) -> UNNotificationAction {
            UNNotificationAction(identifier: id, title: v.title(), options: [.authenticationRequired],
                                 icon: UNNotificationActionIcon(systemImageName: v.systemImage))
        }
        let open = UNNotificationAction(identifier: Action.open, title: "Open", options: [.foreground],
                                        icon: UNNotificationActionIcon(systemImageName: "arrow.up.forward.app"))
        let reply = UNTextInputNotificationAction(identifier: Action.reply, title: "Reply", options: [.authenticationRequired],
                                                  icon: UNNotificationActionIcon(systemImageName: "arrowshape.turn.up.left"),
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let read = UNNotificationAction(identifier: Action.read, title: "Mark as read", options: [],
                                        icon: UNNotificationActionIcon(systemImageName: "envelope.open"))
        // [NOT-2] A failed turn can run again from the notification.
        let retry = UNNotificationAction(identifier: Action.retry, title: "Retry", options: [.authenticationRequired],
                                         icon: UNNotificationActionIcon(systemImageName: "arrow.clockwise"))
        return [
            UNNotificationCategory(identifier: Category.approval,
                                   actions: [verb(Action.approve, .allow), verb(Action.approveSession, .allowSession), verb(Action.deny, .notNow)],
                                   intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.botApproval, actions: [verb(Action.approve, .allow), verb(Action.deny, .notNow)], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.openApproval, actions: [open, verb(Action.deny, .notNow)], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.secretApproval, actions: [verb(Action.approve, .allowOnce), verb(Action.deny, .notNow)], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.unlockApproval, actions: [verb(Action.deny, .notNow)], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.question, actions: [reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.secretQuestion, actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.finished, actions: [reply, read], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.failed, actions: [retry, reply, read], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.host, actions: [read], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.info, actions: [read], intentIdentifiers: []),
        ]
    }

    private func check(_ store: FondationStoreViewModel) async {
        guard let threads = store.shell?.activeThreads else { return }
        let before = watcher.kinds
        let change = watcher.update(threads.map(NoticeThreadState.init))
        if watcher.kinds != before { UserDefaults.standard.set(watcher.kinds, forKey: Self.lastKey) }
        let nc = NoticeCenter.shared
        for key in change.resolved { nc.resolve(key: key) }
        nc.reconcile(threads.map(NoticeThreadState.init), archived: store.archivedThreadIds)
        // The thread on screen is read: clear its notices here and on the other devices.
        if UIApplication.shared.applicationState == .active, let open = nc.threadOnScreen {
            nc.markThreadReadLocally(open)
        }
        if !change.drafts.isEmpty {
            // Before alerting from the background, learn whether the user is on another device.
            if !nc.appActive() { await NoticePresenceSync.shared.refreshIfStale() }
            // [bots] A bot's home thread speaks as the bot (MobileBotActivity). A proactive bot's
            // quiet check stays silent and its own message notifies as "✦ <bot>" with its words
            // (BotProactiveStore.shape, SPEC 13.7).
            for d in change.drafts {
                guard let shaped = await BotProactiveStore.shared.shape(d, bots: store.bots, store: store) else { continue }
                var n = shaped != d ? shaped : await MobileBotActivity.notice(for: d, store: store)
                // Allow / Not now on the notification answer the request it was posted for, never a
                // later one. [IOS-3] The same read keeps the rich preview (command, capture).
                if n.category == .approval || n.category == .question {
                    n = await MobileApprovalRichInfo.prepare(n, store: store)
                }
                let decision = nc.submit(n)
                // Category and outcome only, never the text: why a notice did or did not alert.
                AccountRelayTunnel.appendDiagnostic("[notice] \(n.category) \(decision.reason) \(decision.surfaces.map(\.rawValue).sorted())")
            }
        }
        await checkPullRequests(store)
    }

    /// CI and review changes on the user's pull requests, from the daemon's cached list, every 5 min.
    private func checkPullRequests(_ store: FondationStoreViewModel) async {
        if let l = lastPRCheck, Date().timeIntervalSince(l) < 300 { return }
        lastPRCheck = Date()
        guard store.isConnected,
              let (list, _) = try? await store.fetchMobilePullRequestsCached(state: "open", limit: 30, fresh: false) else { return }
        let states = list.items.map { NoticePullRequestState($0, viewer: list.viewer) }
        for d in prWatcher.update(states) { NoticeCenter.shared.submit(d) }
        // The notices of a closed pull request leave the badge. Apart from this pass: it asks the
        // daemon about each one, and the next check of the threads must not wait for that.
        Task { [weak store] in
            await NoticeCenter.shared.clearClosedPullRequests(open: states) { project, number in
                try? await store?.fetchMobilePullRequestDetail(projectId: project, number: number).state
            }
        }
    }

    /// Santé de la machine (MobileHostPressureWatch) : une notice par type et par heure ; NoticeCenter
    /// décide de l'alerte (seulement hors de l'app, jamais deux fois).
    func notifyHostHealth(title: String, body: String, kind: String) {
        NoticeCenter.shared.submit(NoticeDraft(key: NoticeKeys.host(kind), occurrence: "\(Int(Date().timeIntervalSince1970 / 3600))",
                                               category: .hostHealth, title: title, body: body))
    }

    // MARK: Arrière-plan

    /// Mise en veille : ~30 s de suivi encore, puis un rafraîchissement d'arrière-plan planifié.
    func didEnterBackground() {
        guard let store else { return }
        Task { await NoticePresenceSync.shared.report() }
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "fondation.notify") { [weak self] in
                Task { @MainActor in self?.endBackgroundTask() }
            }
            Task { [weak self] in
                for _ in 0..<5 {
                    try? await Task.sleep(for: .seconds(5))
                    guard let self, self.backgroundTask != .invalid else { return }
                    await store.refreshShell()
                    await self.check(store)
                }
                self?.endBackgroundTask()
            }
        }
        Self.scheduleRefresh()
    }

    /// Retour au premier plan : présence à jour tout de suite (l'autre appareil se tait).
    func didBecomeActive() {
        MobileApprovalOutbox.shared.wake() // [IOS-3]
        Task { await NoticePresenceSync.shared.report() }
        Task {
            await MSPush.shared.sync()
            await refreshRegistration()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    nonisolated static func scheduleRefresh() {
        let r = BGAppRefreshTaskRequest(identifier: refreshTaskId)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    /// BGAppRefreshTask : relit les fils et notifie ce qui a changé depuis la mise en veille ;
    /// retire aussi les notifications des fils lus sur un autre appareil.
    func backgroundRefresh() async {
        Self.scheduleRefresh()
        await MobileApprovalOutbox.shared.flushNow() // [IOS-3] answers waiting for the Mac
        guard let store else { return }
        await store.refreshShell()
        await NoticePresenceSync.shared.refreshIfStale(maxAge: 0)
        await check(store)
    }

    /// Enregistre cet appareil auprès de l'environnement (KV `notifications.devices.<id>` du démon) :
    /// l'environnement sait quels appareils suivent ses fils et avec quel filtre. Faux si l'écriture échoue.
    func register(_ store: FondationStoreViewModel) async -> Bool {
        let id = UIDevice.current.identifierForVendor?.uuidString ?? "device"
        var body: [String: Any] = ["platform": "ios", "onlyWhenNeeded": !MobileNotificationPrefs.enabled(.finished)]
        body["events"] = MobileNoticeEvent.allCases.filter { $0 != .error && $0 != .info && MobileNotificationPrefs.enabled($0) }.map(\.rawValue)
        body["mutedProjects"] = Array(MobileNotificationPrefs.mutedProjects).sorted()
        if UserDefaults.standard.bool(forKey: MobileNotificationPrefs.quietKey) {
            body["quietHours"] = ["start": MobileNotificationPrefs.quietStart, "end": MobileNotificationPrefs.quietEnd,
                                  "timeZone": TimeZone.current.identifier,
                                  "utcOffsetMinutes": TimeZone.current.secondsFromGMT() / 60]
        }
        // [push] What the machine needs to push to this phone (daemon mobile_push.rs).
        body["mutedThreads"] = Array(MobileNoticeCenter.shared.mutedThreads).sorted().prefix(200).map { $0 }
        body["push"] = MSPush.shared.reachable
        if let d = MSPush.shared.accountDeviceID { body["accountDeviceId"] = d }
        body["pushTitles"] = MSPush.shared.showTitles
        // The times in a pushed text ("Usage limit until 9:03 PM") are written the way this phone reads them.
        body["utcOffsetMinutes"] = TimeZone.current.secondsFromGMT() / 60
        body["hour24"] = !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "").contains("a")
        body["liveActivities"] = MSTurnActivity.enabled && MSTurnActivity.available
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        let ok = await store.putKV("notifications.devices.\(id)", json: data)
        if ok { lastRegistration = data }
        return ok
    }

    /// [push] Registers again when something the machine reads changed (push reachability, a new
    /// connection). Only with Device Notifications on, and only when the body changed.
    func refreshRegistration() async {
        guard let store, store.isConnected, UserDefaults.standard.bool(forKey: "fondation.mobile.deviceNotifications"),
              await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized else { return }
        let before = lastRegistration
        lastRegistration = nil
        if !(await register(store)) { lastRegistration = before }
    }

    // MARK: Delegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // NoticeCenter posts system notifications only in the background; in front, the in-app
        // banner speaks. Other notifications (browser intervention) keep the full presentation.
        // [push] A push about the thread on screen is not shown at all.
        let info = notification.request.content.userInfo
        // [notices] Actionable notices: the in-app banner speaks while the app is in front.
        if let options = NoticeCenter.foregroundPresentation(info) { return options }
        // [IOS-3] Result of an answer from a notification: a quiet banner.
        if info[ApprovalNotificationPayload.resultKey] != nil { return [.banner, .list] }
        guard info["noticeKey"] != nil else { return [.banner, .sound, .list] }
        let thread = info["threadId"] as? String
        let onScreen = await MainActor.run {
            thread != nil && UIApplication.shared.applicationState == .active && NoticeCenter.shared.threadOnScreen == thread
        }
        return onScreen ? [] : [.list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        // UIKit updates its app snapshot when this completes and asserts off the main thread. The
        // async form of this method completed on a background thread: a tap on a notification
        // crashed the app (E2E C5). Answer first, then complete on the main thread.
        let done = MainThreadCompletion(completionHandler)
        let answer = ImmutableResponse(value: response)
        Task {
            await self.respond(to: answer.value)
            await MainActor.run { done.call() }
        }
    }

    private nonisolated func respond(to response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let info = response.notification.request.content.userInfo
        // [notices] Approve / Deny / Allow on an actionable notice: answered once, everywhere.
        if await NoticeCenter.shared.handleSystemResponse(actionIdentifier: action, noticeId: NoticeCenter.noticeId(info)) { return }
        let threadId = info["threadId"] as? String
        let key = info["noticeKey"] as? String
        let text = (response as? UNTextInputNotificationResponse)?.userText
        // [bots] A card in a bot's home thread: Allow / Not now answer the notified card only,
        // never the latest open one. A local notice carries `botCard` and `requestId`; a push from
        // the machine carries the bot category and the card id in `occurrence` (`card:<request id>`).
        let pushedCard = FondationBotNotice.cardRequestId(occurrence: info["occurrence"] as? String)
        let isBotCard = info["botCard"] != nil || pushedCard != nil
            || response.notification.request.content.categoryIdentifier == Category.botApproval
        // The approval request the notification was posted for: `requestId` on a local notice,
        // `occurrence` (`approval:<request id>`) on a push from the Mac.
        let requestId = ((info[MSNotificationActions.requestIdKey] as? String).flatMap { $0.isEmpty ? nil : $0 })
            ?? (isBotCard ? pushedCard : MSNotificationActions.approvalRequestId(occurrence: info["occurrence"] as? String))
        // [IOS-3] Allow / Not now go through the outbox: sent until the Mac confirms, result shown.
        if let scope = Self.scope(action: action, bot: isBotCard) {
            guard let threadId, let requestId else {
                await MainActor.run { MSNotificationActions.postUnbound(bot: isBotCard) }
                return
            }
            let content = response.notification.request.content
            let asked = info[ApprovalNotificationPayload.secretKey] ?? info[ApprovalNotificationPayload.commandKey]
            let summary = ApprovalNotificationPayload.summary(command: asked as? String,
                                                              fallback: content.body.isEmpty ? content.title : content.body)
            let notificationId = response.notification.request.identifier
            var machine = info[ApprovalNotificationPayload.machineKey] as? String
            if machine == nil { machine = await MainActor.run { self.store?.shell?.environment.name } }
            let machineName = machine ?? "your Mac"
            let answer = PendingApprovalAnswer(threadId: threadId, requestId: requestId,
                                               // An older daemon still sends the session button: a saved password is allowed once from here.
                                               choice: SecretApprovalID.narrowed(scope, requestId: requestId), isBot: isBotCard,
                                               notificationId: notificationId, noticeKey: key, summary: summary, machine: machineName)
            await MainActor.run { MobileApprovalOutbox.shared.answer(answer) }
            return
        }
        await handle(action: action, key: key, threadId: threadId, requestId: requestId, text: text)
    }

    /// [CORE-1] What an action sends: Allow is once for a thread, the session for a bot.
    private nonisolated static func scope(action: String, bot: Bool) -> ApprovalScope? {
        let subject: ApprovalSubject = bot ? .bot : .command
        switch action {
        case Action.approve: return ApprovalVerb.allow.scope(for: subject)
        case Action.approveSession: return ApprovalVerb.allowSession.scope(for: subject)
        case Action.deny: return ApprovalVerb.notNow.scope(for: subject)
        default: return nil
        }
    }

    private func handle(action: String, key: String?, threadId: String?, requestId: String?, text: String?) async {
        // An answer that fails keeps its notice unread: the failure notification says to open the app.
        let answers = action == Action.reply || action == Action.retry
        if !answers { markRead(key: key, threadId: threadId) }
        guard let threadId else { return }
        guard let store else {
            // [push] Cold launch from a notification: replayed once the store starts.
            pendingTap = (action, key, threadId, requestId, text)
            return
        }
        switch action {
        case UNNotificationDefaultActionIdentifier, Action.open:
            // #12: a coordinator's sub-agent opens the coordinator chat, where its card and question are.
            let target = CoordinatorMode.openTarget(threadId, threads: store.shell?.activeThreads ?? [])
            NotificationCenter.default.post(name: .mobileB2PushThread, object: target)
        case Action.retry:
            // [NOT-2] The failed turn runs again; a refusal or no answer says so.
            if await store.retryFailedTurn(threadId: threadId) == .started {
                markRead(key: key, threadId: threadId)
            } else {
                MSNotificationActions.postFailure()
            }
        case Action.reply:
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let waits = store.shell?.activeThreads.first { $0.id == threadId }?.runState.isAwaitingInput == true
            let page = await MSNotificationActions.page(base: store.baseURL, threadId: threadId)
            switch NotificationReply.of(page: page, awaitsInput: waits) {
            case .message:
                // Written on this device first (#16): what does not leave now leaves when the app is back.
                markRead(key: key, threadId: threadId)
                await store.sendThroughOutbox(text, to: threadId)?.value
                await store.refreshShell() // a phone that slept counts as offline until the Mac answers
                await MessageOutbox.shared.run(threadId, host: store)
                if MessageOutbox.shared.holdsUnsent(threadId) { MSNotificationActions.postWaiting() }
            case .answer(let rid):
                if await MSNotificationActions.answer(base: store.baseURL, threadId: threadId, requestId: rid, text: text) {
                    markRead(key: key, threadId: threadId)
                } else {
                    MessageOutbox.shared.reject(threadId, RejectedMessage(text: text, reason: ""))
                    MSNotificationActions.postFailure()
                }
            case .draft:
                MessageOutbox.shared.reject(threadId, RejectedMessage(text: text, reason: ""))
                MSNotificationActions.postFailure()
            case .refused: MSNotificationActions.postFailure()
            }
        default: break
        }
        await store.refreshShell()
    }

    private func markRead(key: String?, threadId: String?) {
        if let key { NoticeCenter.shared.setRead(key, true) }
        if let threadId { NoticeCenter.shared.markThreadReadLocally(threadId) }
    }
}

/// Réponses envoyées depuis une notification, sans changer le fil ouvert dans l'app.
enum MSNotificationActions {
    /// Clé `userInfo` de la demande d'approbation qu'une notification montre (notice locale ou push).
    static let requestIdKey = "requestId"
    private static let approvalPrefix = "approval:"

    /// Occurrence of a thread approval notice bound to its request (MobileApprovalRichInfo.prepare).
    nonisolated static func approvalOccurrence(_ requestId: String) -> String { approvalPrefix + requestId }

    /// The request a notice is about: a thread's (`approval:<id>`) or a bot's card (`card:<id>`).
    nonisolated static func requestId(occurrence: String?) -> String? {
        FondationBotNotice.cardRequestId(occurrence: occurrence) ?? approvalRequestId(occurrence: occurrence)
    }

    /// Demande d'une occurrence `approval:<request id>` (push du Mac), sinon nil.
    nonisolated static func approvalRequestId(occurrence: String?) -> String? {
        guard let o = occurrence, o.hasPrefix(approvalPrefix) else { return nil }
        let rid = String(o.dropFirst(approvalPrefix.count))
        return rid.isEmpty ? nil : rid
    }

    private nonisolated static let questionPrefix = "question:"

    nonisolated static func questionOccurrence(_ requestId: String) -> String { questionPrefix + requestId }

    nonisolated static func isSecretQuestion(occurrence: String?) -> Bool {
        guard let o = occurrence, o.hasPrefix(questionPrefix) else { return false }
        return SecretApprovalID.matches(String(o.dropFirst(questionPrefix.count)))
    }

    /// `userInfo` d'une notice d'approbation liée : la demande qu'Approve / Deny peuvent viser.
    nonisolated static func approvalUserInfo(_ r: NoticeRecord) -> [String: String] {
        guard r.category == .approval, let o = r.occurrence, o.hasPrefix(approvalPrefix) else { return [:] }
        let rid = String(o.dropFirst(approvalPrefix.count))
        return rid.isEmpty ? [:] : [requestIdKey: rid]
    }

    static func page(base: URL, threadId: String) async -> TimelinePage? {
        guard let (data, resp) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/threads/\(threadId)")),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(TimelinePage.self, from: data)
    }

    /// Allow / Not now on a notification not tied to one request: nothing is sent, and it says so.
    static func postUnbound(bot: Bool) {
        postFeedback("Open Fondation to answer", "This notification is not tied to one \(bot ? "card" : "request"), so nothing was sent.")
    }

    /// The answer to one open question (NotificationReply): true when the Mac took it.
    static func answer(base: URL, threadId: String, requestId: String, text: String) async -> Bool {
        await dispatch(base: base, ["type": "respond_user_input", "thread_id": threadId, "request_id": requestId, "answer": text])
    }

    /// Vrai seulement sur une réponse 2xx du démon.
    private static func dispatch(base: URL, _ command: [String: Any]) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: ["idempotency_key": "k_\(UUID().uuidString)", "command": command])
            let (_, resp) = try await DaemonClient.shared.data(for: req)
            guard let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
                AccountRelayTunnel.appendDiagnostic("[notify-action] dispatch refused: HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
                return false
            }
            return true
        } catch {
            AccountRelayTunnel.appendDiagnostic("[notify-action] dispatch failed: \(FondationErrorText.describe(error))")
            return false
        }
    }

    /// L'action n'a pas abouti : une notification le dit, au lieu de faire comme si c'était fait.
    static func postFailure() {
        postFeedback("Action failed, open the app", "Your answer was not sent. Open Fondation to answer.")
    }

    /// The reply waits on this device: it leaves when the app is open and connected.
    static func postWaiting() {
        postFeedback("Reply not sent yet", "Open Fondation to send it.")
    }

    private static func postFeedback(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.interruptionLevel = .passive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "notify.action.\(UUID().uuidString)", content: c, trigger: nil))
    }
}

struct MobileSettingsNotifications: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.deviceNotifications") private var device = false
    @AppStorage(MobileNotificationPrefs.onlyNeededKey) private var onlyNeeded = true
    @AppStorage(MSTurnActivity.enabledKey) private var live = true
    @AppStorage("fondation.mobile.notify.approval") private var approval = true
    @AppStorage("fondation.mobile.notify.question") private var question = true
    @AppStorage("fondation.mobile.notify.failed") private var failed = true
    @AppStorage("fondation.mobile.notify.hostHealth") private var hostHealth = true
    @AppStorage("fondation.mobile.notify.pullRequest") private var pullRequest = true
    @AppStorage(MobileNotificationPrefs.soundKey) private var sound = true
    @AppStorage(MobileNotificationPrefs.inAppKey) private var inApp = true
    @AppStorage(MSPush.titlesKey) private var pushTitles = false
    @AppStorage(MobileNotificationPrefs.quietKey) private var quiet = false
    @AppStorage(MobileNotificationPrefs.quietStartKey) private var quietStart = 22 * 60
    @AppStorage(MobileNotificationPrefs.quietEndKey) private var quietEnd = 7 * 60
    @State private var mutedProjects = MobileNotificationPrefs.mutedProjects
    @State private var center = MobileNoticeCenter.shared
    @State private var status: UNAuthorizationStatus?
    @State private var error: (String, String)?
    @State private var askOpenSettings = false
    @State private var askDisable = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        MSPage(spacing: 21) {
            MSSection {
                MSRowLayout(icon: statusIcon, label: "System permission", description: statusDetail, wideAccessory: true) {
                    Text(statusLabel).textFont(MSType.footnote).foregroundStyle(statusTint)
                }
                .accessibilityElement(children: .combine)
                MSActionRow(icon: "gearshape", label: "Open Settings", hint: "Opens Fondation's notification settings in the Settings app.",
                            separated: true, chevron: false) { openSettings() }
            }
            MSSection("Agent activity", info: "While you use Fondation on another device, this device stays quiet. Reading a chat anywhere clears its notifications here. Repeats of the same event are grouped into one notification.") {
                MSSwitch(icon: "bell.badge", label: "Device Notifications", subtitle: subtitle, hint: "Agent activity updates for eligible environments.",
                         isOn: Binding(get: { device && status == .authorized }, set: { v in Task { await change(v) } }),
                         disabled: status == nil)
                MSSwitch(icon: "person.badge.clock", label: "Only when a chat needs you", hint: "Approvals, questions and failures. Finished turns stay quiet.",
                         isOn: Binding(get: { onlyNeeded }, set: { v in onlyNeeded = v; Task { await updateRegistration() } }), separated: true, disabled: status == nil)
                MSSwitch(icon: "bolt.circle", label: "Live Activity Updates", subtitle: liveSubtitle, hint: "The running turn on the Lock Screen and in the Dynamic Island.",
                         isOn: Binding(get: { live && MSTurnActivity.available }, set: { v in live = v; MSTurnActivity.shared.sync(store) }),
                         separated: true, disabled: !MSTurnActivity.available)
            }
            MSSection("Notify me about") {
                eventSwitch("hand.raised", "Approval requests", $approval, first: true)
                eventSwitch("questionmark.bubble", "Questions and mentions", $question)
                eventSwitch("xmark.octagon", "Failures", $failed)
                eventSwitch("checkmark.circle", "Finished runs",
                            Binding(get: { !onlyNeeded }, set: { onlyNeeded = !$0 }))
                eventSwitch("exclamationmark.triangle", "Computer health", $hostHealth)
                eventSwitch("arrow.triangle.pull", "Pull request and CI updates", $pullRequest)
            }
            MSSection("Delivery", info: "In-app banners show above the composer for other chats while Fondation is open. The chat on screen never notifies. When the machine is linked to your Fondation account, alerts also reach this iPhone by push while the app is closed.") {
                MSSwitch(icon: "speaker.wave.2", label: "Sound", isOn: $sound)
                MSSwitch(icon: "rectangle.topthird.inset.filled", label: "In-app banners", isOn: $inApp, separated: true)
                // [push] Privacy of notifications that reach this iPhone by push through Fondation Connect.
                MSSwitch(icon: "text.bubble", label: "Show chat titles",
                         hint: "Notifications sent while Fondation is closed show the chat title. Off: \"Turn finished in <project>\".",
                         isOn: Binding(get: { pushTitles }, set: { v in pushTitles = v; Task { await updateRegistration() } }),
                         separated: true)
            }
            MSSection("Quiet hours", info: "During quiet hours notifications arrive silently in Notification Center.") {
                MSSwitch(icon: "moon", label: "Quiet hours", isOn: Binding(get: { quiet }, set: { quiet = $0; Task { await updateRegistration() } }))
                if quiet {
                    timeRow("From", minutes: $quietStart)
                    timeRow("To", minutes: $quietEnd)
                }
            }
            if let projects = store.shell?.projects, !projects.isEmpty {
                MSSection("Projects", info: "Muted projects stay in the notification history without alerts.") {
                    ForEach(Array(projects.enumerated()), id: \.element.id) { i, p in
                        MSSwitch(icon: "folder", label: p.name,
                                 isOn: Binding(get: { !mutedProjects.contains(p.id) },
                                               set: { on in
                                                   if on { mutedProjects.remove(p.id) } else { mutedProjects.insert(p.id) }
                                                   MobileNotificationPrefs.mutedProjects = mutedProjects
                                                   Task { await updateRegistration() }
                                               }),
                                 separated: i > 0)
                    }
                }
            }
            MSSection {
                MSLinkRow(icon: "tray", label: "Notification history",
                          value: center.unreadCount > 0 ? "\(center.unreadCount) unread" : nil) {
                    MobileNotificationInbox()
                }
                if !center.mutedThreads.isEmpty {
                    MSActionRow(icon: "bell.slash", label: "Unmute all chats", value: "\(center.mutedThreads.count)",
                                separated: true, chevron: false) {
                        for t in center.mutedThreads { center.setMuted(thread: t, false) }
                    }
                }
            }
        }
        .msPageChrome("Notifications")
        .animation(MobileMotion.snappy, value: quiet)
        .alert(error?.0 ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} } message: { Text(error?.1 ?? "") }
        // handleDeviceNotificationsChange(false) : les notifications se coupent dans les réglages système.
        .alert("Disable notifications", isPresented: $askDisable) {
            Button("Cancel", role: .cancel) {}
            Button("Open Settings") { openSettings() }
        } message: { Text("Open system Settings to disable notifications for Fondation.") }
        .alert("Notifications disabled", isPresented: $askOpenSettings) {
            Button("Cancel", role: .cancel) {}
            Button("Open Settings") { openSettings() }
        } message: { Text("Notifications were denied for this app. Open Settings to enable them.") }
        .task { await refresh() }
        // Retour des Réglages iOS : l'état de la permission a pu changer.
        .onChange(of: phase) { _, p in if p == .active { Task { await refresh() } } }
    }

    private func eventSwitch(_ icon: String, _ label: String, _ on: Binding<Bool>, first: Bool = false) -> some View {
        MSSwitch(icon: icon, label: label,
                 isOn: Binding(get: { on.wrappedValue }, set: { on.wrappedValue = $0; Task { await updateRegistration() } }),
                 separated: !first)
    }

    private func timeRow(_ label: String, minutes: Binding<Int>) -> some View {
        let date = Binding<Date>(
            get: { Calendar.current.startOfDay(for: Date()).addingTimeInterval(TimeInterval(minutes.wrappedValue * 60)) },
            set: { d in
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                minutes.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0)
                Task { await updateRegistration() }
            })
        return VStack(spacing: 0) {
            MSSeparator.row(icon: "clock")
            MSRowLayout(icon: "clock", label: label) {
                DatePicker(label, selection: date, displayedComponents: .hourAndMinute).labelsHidden()
            }
        }
    }

    private var statusLabel: String {
        switch status {
        case nil: return "Checking…"
        case .authorized?: return "Allowed"
        case .provisional?: return "Delivered quietly"
        case .ephemeral?: return "Allowed"
        case .denied?: return "Off"
        case .notDetermined?: return "Not asked yet"
        @unknown default: return "Unknown"
        }
    }

    private var statusDetail: String? {
        switch status {
        case .denied?: return "Turn on Allow Notifications for Fondation in Settings."
        case .notDetermined?: return nil
        default: return nil
        }
    }

    private var statusIcon: String { status == .denied ? "bell.slash" : "bell" }
    private var statusTint: Color { status == .denied ? MStyle.danger : status == .authorized ? MStyle.emerald : MStyle.muted }

    /// Live Activities run on this iPhone; with Fondation Connect push they also move while the app is closed.
    private var liveSubtitle: String? {
        MSTurnActivity.available ? nil : "Live Activities unavailable"
    }

    private var subtitle: String? {
        switch status {
        case nil: return "Checking…"
        case .denied?: return "Notifications disabled"
        default: return nil
        }
    }

    private func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func change(_ on: Bool) async {
        if !on {
            askDisable = true
            return
        }
        await refresh()
        // Réglages de test : `notif-fail` (la demande d'autorisation échoue), `notif-register-fail`
        // (accès accordé mais l'appareil n'est pas enregistré auprès de l'environnement).
        if MSTest.on("notif-fail") {
            error = ("Notifications unavailable", "Could not request notification permission.")
            return
        }
        switch status {
        case .denied?:
            askOpenSettings = true
        case .notDetermined?:
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                if !granted { error = ("Notifications disabled", "Notifications were not enabled.") }
                device = granted
            } catch {
                self.error = ("Notifications unavailable", "Could not request notification permission.")
            }
        default:
            device = true
        }
        await refresh()
        // Accès accordé : enregistrement auprès de l'environnement (réglage de test `notif-register-fail` :
        // l'écriture n'est pas tentée et échoue).
        if device && status == .authorized {
            let ok = MSTest.on("notif-register-fail") ? false : await MSNotifier.shared.register(store)
            if !ok {
                error = ("Couldn't finish enabling notifications", "Notification access was granted, but this device could not be registered with \(msHostLabel(store)). Notifications will start once registration succeeds.")
            }
        }
        MSNotifier.shared.start(store)
    }

    /// Le choix reste sur l'appareil ; l'environnement le reçoit à la prochaine ouverture s'il est injoignable.
    private func updateRegistration() async {
        guard device && status == .authorized else { return }
        if !(await MSNotifier.shared.register(store)) {
            error = ("Couldn't update notifications", "Your choice is saved, but this device could not reach \(msHostLabel(store)). It will apply the next time you open the app.")
        }
    }

    private func openSettings() {
        guard let u = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        UIApplication.shared.open(u) { ok in
            if !ok { Task { @MainActor in error = ("Couldn't open Settings", "Open system Settings to disable notifications for Fondation.") } }
        }
    }
}

/// UNNotificationResponse is an immutable value object that the SDK does not mark Sendable.
private struct ImmutableResponse: @unchecked Sendable {
    let value: UNNotificationResponse
}

/// A UIKit completion handler carried to the main actor. UIKit hands it over on the main thread and
/// it is called there once.
private struct MainThreadCompletion: @unchecked Sendable {
    private let body: () -> Void
    init(_ body: @escaping () -> Void) { self.body = body }
    @MainActor func call() { body() }
}
