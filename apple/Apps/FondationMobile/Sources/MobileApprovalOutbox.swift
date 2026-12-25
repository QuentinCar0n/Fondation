import FondationKit
import FondationWidgetCore
import Foundation
import Network
import UIKit
import UserNotifications

// [IOS-3] Approvals answered from a notification. The answer is sent until the daemon confirms
// it (same idempotency key on every try), and the user always sees the result: the asking
// notification is replaced by "Allowed · git push" (gone after 4 s), or by "Answer will be sent
// when <Mac> is back" while the answer waits in a persistent outbox. The outbox is tried again
// with backoff while the app lives, when the network comes back, when the app wakes, and from
// the background refresh.

@MainActor
final class MobileApprovalOutbox {
    static let shared = MobileApprovalOutbox()
    private static let storageKey = "fondation.mobile.approvalOutbox.v1"

    private var queue: ApprovalAnswerQueue
    private weak var store: FondationStoreViewModel?
    private var loop: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var sending: Set<String> = []

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.storageKey)
        queue = data.flatMap { try? JSONDecoder().decode(ApprovalAnswerQueue.self, from: $0) } ?? ApprovalAnswerQueue()
    }

    var pendingCount: Int { queue.items.count }

    func start(_ store: FondationStoreViewModel) {
        self.store = store
        if monitor == nil {
            let m = NWPathMonitor()
            m.pathUpdateHandler = { path in
                guard path.status == .satisfied else { return }
                Task { @MainActor in MobileApprovalOutbox.shared.wake() }
            }
            m.start(queue: DispatchQueue(label: "fondation.approval-outbox.path"))
            monitor = m
        }
        wake()
    }

    /// App back in front, network back, background refresh: every waiting answer is due now.
    func wake() {
        guard !queue.isEmpty else { return }
        queue.makeAllDue()
        save()
        schedule()
    }

    /// Background refresh: one pass, awaited.
    func flushNow() async {
        queue.makeAllDue()
        await flushDue()
    }

    /// A tap on Allow / Not now. Kept in the outbox first, then tried at once with background
    /// time (the tunnel may still be opening after a launch from the notification). Returns at
    /// once so the notification action completes; the result replaces the notification.
    func answer(_ a: PendingApprovalAnswer) {
        queue.add(a)
        save()
        startBackgroundWork(seconds: 28) { [weak self] in
            guard let self else { return }
            let start = Date()
            var attempt = 0
            // Quick tries for about 12 s, then the user is told the answer waits.
            while Date().timeIntervalSince(start) < 12, !Task.isCancelled {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(1500 * attempt)) }
                attempt += 1
                if await self.send(a.id) != .retry { return }
            }
            guard let still = self.queue[a.id] else { return }
            let t = ApprovalResultText.queued(still)
            self.postResult(still, title: t.title, body: t.body, removeAfter: nil)
            AccountRelayTunnel.appendDiagnostic("[approval-outbox] queued after \(still.attempts) tries")
            MSNotifier.scheduleRefresh()
            self.schedule()
            // The rest of the background time: a network that comes back quickly.
            while self.queue[a.id] != nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                self.queue.makeAllDue()
                await self.flushDue()
            }
        }
    }

    // MARK: Sending

    private func schedule() {
        loop?.cancel()
        guard !queue.isEmpty else { return }
        loop = Task { [weak self] in
            while let self, !Task.isCancelled, let next = self.queue.nextAttemptAt {
                let wait = max(next.timeIntervalSinceNow, 0.5)
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return }
                await self.flushDue()
            }
        }
    }

    private func flushDue() async {
        for old in queue.dropExpired() {
            let t = ApprovalResultText.expired(old)
            postResult(old, title: t.title, body: t.body, removeAfter: nil)
        }
        save()
        for a in queue.due() { _ = await send(a.id) }
    }

    /// One try of one answer. Removes it from the outbox unless it should be tried again.
    @discardableResult
    private func send(_ id: String) async -> ApprovalSendOutcome {
        guard let a = queue[id] else { return .confirmed }
        guard !sending.contains(id) else { return .retry }
        sending.insert(id)
        defer { sending.remove(id) }
        let outcome = await attempt(a)
        apply(outcome, to: a)
        return outcome
    }

    /// Checks that this very request is still open, then answers it.
    private func attempt(_ a: PendingApprovalAnswer) async -> ApprovalSendOutcome {
        let base = store?.baseURL ?? MobileActiveEnvironment.launchURL()
        guard let items = await Self.page(base: base, threadId: a.threadId) else { return .retry }
        if let card = items.first(where: { $0.kind.type == "approval_request" && $0.kind.requestId == a.requestId }),
           card.kind.decision == nil {
            if a.isBot, a.choice.approves { recordGo(a, card: card) }
            return ApprovalSendOutcome.dispatch(status: await Self.dispatch(base: base, a))
        }
        let decided = items.first { $0.kind.requestId == a.requestId }?.kind.decision
        return .closed(decisionApproves: decided.map(Self.approves), choice: a.choice)
    }

    /// An answer from Shortcuts or Siri (#3): the same check and the same call, without the outbox. The
    /// person gets the result at once, so nothing stays here to be sent later without them.
    func answerNow(_ a: PendingApprovalAnswer) async -> ApprovalSendOutcome {
        var outcome = await attempt(a)
        // Same id, so the same idempotency key: a try whose answer was lost is applied once.
        if outcome == .retry {
            try? await Task.sleep(for: .seconds(1))
            outcome = await attempt(a)
        }
        if outcome == .confirmed {
            queue.items.filter { $0.threadId == a.threadId && $0.requestId == a.requestId }.forEach { queue.remove($0.id) }
            save()
            NoticeCenter.shared.markThreadReadLocally(a.threadId)
        }
        if let store { await store.refreshShell() }
        return outcome
    }

    private func apply(_ outcome: ApprovalSendOutcome, to a: PendingApprovalAnswer) {
        switch outcome {
        case .retry:
            queue.markFailed(a.id)
            save()
            return
        case .confirmed:
            let t = ApprovalResultText.confirmed(a)
            postResult(a, title: t.title, body: t.body, removeAfter: 4)
            if let key = a.noticeKey { NoticeCenter.shared.setRead(key, true) }
            NoticeCenter.shared.markThreadReadLocally(a.threadId)
        case .alreadyAnswered:
            let t = ApprovalResultText.alreadyAnswered(a)
            postResult(a, title: t.title, body: t.body, removeAfter: 6)
            if let key = a.noticeKey { NoticeCenter.shared.setRead(key, true) }
        case .refused:
            let t = ApprovalResultText.refused(a)
            postResult(a, title: t.title, body: t.body, removeAfter: nil)
        }
        AccountRelayTunnel.appendDiagnostic("[approval-outbox] \(outcome) after \(a.attempts + 1) tries")
        queue.remove(a.id)
        save()
        if let store { Task { await store.refreshShell() } }
    }

    private static func approves(_ d: ApprovalDecisionValue) -> Bool {
        if case .deny = d { return false }
        return true
    }

    /// Allow on a bot card counts toward "Always allow <App>", as Go did.
    private func recordGo(_ a: PendingApprovalAnswer, card: TurnItem) {
        guard let bot = store?.bots.first(where: { $0.homeThreadId == a.threadId }),
              let app = BotApprovalCardText.targetApp(card) else { return }
        _ = BotGoCounter().recordGo(botId: bot.id, bundleId: app, requestId: a.requestId,
                                    alreadyAllowed: BotApprovalCardText.isAllowed(app, bot: bot))
    }

    static func page(base: URL, threadId: String) async -> [TurnItem]? {
        var req = URLRequest(url: base.appendingPathComponent("api/threads/\(threadId)"))
        req.timeoutInterval = 6
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONDecoder().decode(TimelinePage.self, from: data))?.items
    }

    /// HTTP status of `respond_approval`, nil without a response.
    private static func dispatch(base: URL, _ a: PendingApprovalAnswer) async -> Int? {
        let decision: Any = a.choice == .decline ? ["deny": ["feedback": NSNull()]] : a.choice.decision
        let body: [String: Any] = ["idempotency_key": a.id, "command": [
            "type": "respond_approval", "thread_id": a.threadId, "request_id": a.requestId, "decision": decision]]
        var req = URLRequest(url: base.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (_, resp) = try await DaemonClient.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode
        } catch {
            AccountRelayTunnel.appendDiagnostic("[approval-outbox] dispatch failed: \(FondationErrorText.describe(error))")
            return nil
        }
    }

    // MARK: Result notification

    /// Replaces the asking notification (same identifier), quietly. Removed after `removeAfter` s.
    private func postResult(_ a: PendingApprovalAnswer, title: String, body: String, removeAfter: TimeInterval?) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.interruptionLevel = .passive
        c.threadIdentifier = a.threadId
        c.userInfo = [ApprovalNotificationPayload.resultKey: "1", "threadId": a.threadId]
        let id = a.notificationId
        let center = UNUserNotificationCenter.current()
        center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
        guard let removeAfter else { return }
        startBackgroundWork(seconds: removeAfter + 2) {
            try? await Task.sleep(for: .seconds(removeAfter))
            // Only our own result: a newer approval may use the same identifier by now.
            let delivered = await center.deliveredNotifications()
            if delivered.contains(where: { $0.request.identifier == id && $0.request.content.userInfo[ApprovalNotificationPayload.resultKey] != nil }) {
                center.removeDeliveredNotifications(withIdentifiers: [id])
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(queue) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }
}

/// Runs `work` (at most `seconds`) with background time asked of iOS before this returns, so it
/// goes on after the notification action completes or the app leaves the screen.
@MainActor
private func startBackgroundWork(seconds: TimeInterval, _ work: @escaping @MainActor () async -> Void) {
    let bg = BackgroundTaskBox()
    bg.id = UIApplication.shared.beginBackgroundTask(withName: "fondation.approval") {
        MainActor.assumeIsolated { bg.end() }
    }
    let task = Task { @MainActor in await work() }
    Task { @MainActor in
        let timeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            task.cancel()
        }
        await task.value
        timeout.cancel()
        bg.end()
    }
}

@MainActor
private final class BackgroundTaskBox {
    var id = UIBackgroundTaskIdentifier.invalid
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

// MARK: Rich preview

/// What the content extension shows for an approval notice: command, source, machine, and the
/// bot capture copied to the app group. Kept by notice key until the deliverer posts it.
enum MobileApprovalRichInfo {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var byKey: [String: [String: String]] = [:]
    }
    private static let box = Box()

    /// `userInfo` additions for a notice about to be posted (deliverer `extraInfo`).
    nonisolated static func userInfo(_ r: NoticeRecord) -> [String: String] {
        guard r.category == .approval else { return [:] }
        box.lock.lock()
        defer { box.lock.unlock() }
        return box.byKey[r.key] ?? [:]
    }

    private nonisolated static func set(_ key: String, _ info: [String: String]) {
        box.lock.lock()
        box.byKey[key] = info
        box.lock.unlock()
    }

    /// Reads the approval the notice is about once, binds a thread notice to its request (as
    /// `MSNotificationActions.bindApproval` did) and keeps the preview fields.
    @MainActor
    static func prepare(_ d: NoticeDraft, store: FondationStoreViewModel) async -> NoticeDraft {
        guard d.category == .approval || d.category == .question, let tid = d.threadId else { return d }
        let isBot = d.occurrence?.hasPrefix(FondationBotNotice.cardOccurrence("")) == true
        guard let items = await MobileApprovalOutbox.page(base: store.baseURL, threadId: tid) else { return d }
        var out = d
        if d.category == .question {
            if let rid = items.last(where: { $0.kind.type == "user_input_request" && $0.kind.requestId != nil && $0.kind.answer == nil })?.kind.requestId {
                out.occurrence = MSNotificationActions.questionOccurrence(rid)
            }
            return out
        }
        let open = items.filter { $0.kind.type == "approval_request" && $0.kind.requestId != nil && $0.kind.decision == nil }
        let card: TurnItem?
        if isBot {
            let rid = FondationBotNotice.cardRequestId(occurrence: d.occurrence)
            card = open.first { $0.kind.requestId == rid }
        } else {
            card = open.last
            if let rid = card?.kind.requestId { out.occurrence = MSNotificationActions.approvalOccurrence(rid) }
        }
        guard let card else { return out }
        var info: [String: String] = [:]
        // The request is the body, unless the person turned previews off for this app: it is then read in
        // the app. On a locked phone the system hides the body, as its settings say.
        let previews = await UNUserNotificationCenter.current().notificationSettings().showPreviewsSetting != .never
        if previews, !card.isSecretApproval, let shown = ThreadStatusLine.approvalExcerpt(card, room: .notification) {
            out.body = shown.text
            if shown.isWhole { info[ApprovalNotificationPayload.wholeKey] = "1" }
        }
        let thread = store.shell?.activeThreads.first { $0.id == tid }
        let bot = store.bots.first { $0.homeThreadId == tid }
        if let bot {
            info[ApprovalNotificationPayload.botNameKey] = bot.name.isEmpty ? "Bot" : bot.name
            info[ApprovalNotificationPayload.sourceKey] = bot.name
        } else if let pid = thread?.projectId, let p = store.shell?.projects.first(where: { $0.id == pid }) {
            info[ApprovalNotificationPayload.sourceKey] = p.name
        }
        if let m = store.shell?.environment.name, !m.isEmpty { info[ApprovalNotificationPayload.machineKey] = m }
        if let title = card.secretApprovalTitle {
            info[ApprovalNotificationPayload.secretKey] = title
        } else if let cmd = isBot ? card.kind.command : ApprovalSummary.text(title: card.kind.title, command: card.kind.command) {
            info[ApprovalNotificationPayload.commandKey] = ApprovalSummary.cut(cmd, max: 600, lines: 100)
        }
        if let path = card.kind.previewPath, isBotPreviewPath(path), let rid = card.kind.requestId,
           let file = await savePreview(base: store.baseURL, path: path, requestId: rid) {
            info[ApprovalNotificationPayload.previewFileKey] = file
            if let t = card.kind.previewTarget.flatMap(ApprovalNotificationPayload.encodeTarget) {
                info[ApprovalNotificationPayload.previewTargetKey] = t
            }
        }
        set(out.key, info)
        return out
    }

    /// Copies the capture into the app group for the extension. Old captures are removed.
    private static func savePreview(base: URL, path: String, requestId: String) async -> String? {
        guard let dir = ApprovalNotificationPayload.previewDirectory() else { return nil }
        var req = URLRequest(url: base.appendingPathComponent(String(path.drop { $0 == "/" })))
        req.timeoutInterval = 8
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200, UIImage(data: data) != nil else { return nil }
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if d < cutoff { try? fm.removeItem(at: f) }
        }
        let safe = requestId.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let name = "\(safe).img"
        guard (try? data.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil else { return nil }
        return name
    }
}
