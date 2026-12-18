import ActivityKit
import FondationKit
import FondationWidgetCore
import Foundation
import UIKit
import UserNotifications

// Bots on the iPhone, outside the bots screens:
// - Live Activity of each bot at work: it starts when the bot goes to `working`, follows every
//   `bot.journal` event (tool and short app name only), and ends on `idle`, `stopped`, `blocked`
//   or when the bot is deleted. Updates stay a few seconds apart (iOS update budget). Its Stop
//   button is the global stop (BotStopAllIntent through FondationBotBridge.stopAll).
// - Notifications of a bot's home thread (MSNotifier): a card is titled with the bot's name, reads
//   "<tool> in <app>", and has "Go" (approve_session) and "Not now" (deny), bound to that card; a finished
//   turn reads "<bot> finished a turn", or the report's first line for a turn the user typed.
//   Never the card detail, typed text or field values.
// Driven by the app from the events it already receives, like MSTurnActivity: no push.

@MainActor
final class MobileBotActivity {
    static let shared = MobileBotActivity()

    private struct Tracked {
        var activityId: String
        var sent: FondationBotAttributes.ContentState
        /// Journal entry already there when the activity started: an older action is not shown.
        var startEntryId: String?
        var throttle = FondationBotThrottle(interval: MobileBotActivity.updateInterval)
    }

    /// At most one update every few seconds per bot; a burst of actions shows the latest one.
    nonisolated static let updateInterval: TimeInterval = 3
    /// Requests to the Mac from notifications and the Stop button: short, so nothing waits long.
    nonisolated static let requestTimeout: TimeInterval = 5
    private weak var store: FondationStoreViewModel?
    private var tracked: [String: Tracked] = [:]
    /// Ended activities still on screen (5 min), ended at once when the same bot works again.
    private var ended: [String: String] = [:]
    /// Bots whose activity could not start this working spell (logged once, not retried).
    private var failedStart: Set<String> = []
    private var task: Task<Void, Never>?
    private var clearedStale = false

    /// Called from the App's `init`, before any intent can run: a Stop pressed while the app is
    /// not running launches it in the background, with no scene and no view task.
    static func wireStopBridge() {
        FondationBotBridge.stopAll = { try await MobileBotActivity.shared.stopAll() }
    }

    func start(_ store: FondationStoreViewModel) {
        self.store = store
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.sync(store)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Global stop, tried twice (the tunnel may still be opening after a cold launch).
    private func stopAll() async throws {
        let base = store?.baseURL ?? MobileActiveEnvironment.launchURL()
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            if await Self.post(base: base, path: "api/bots/stop-all", body: nil) {
                if let store {
                    await store.refreshBots()
                    sync(store)
                }
                return
            }
        }
        throw BotStopError.unreachable
    }

    func sync(_ store: FondationStoreViewModel) {
        guard MSTurnActivity.enabled, MSTurnActivity.available else {
            for id in Array(tracked.keys) { end(id, status: nil) }
            return
        }
        if !clearedStale {
            // Activities left by an earlier launch: the app cannot tell their bot's state yet.
            // A bot still at work gets a new one on the next pass.
            clearedStale = true
            let ids = Activity<FondationBotAttributes>.activities.map(\.id)
            Task.detached { for id in ids { await Self.find(id)?.end(nil, dismissalPolicy: .immediate) } }
        }
        let now = Date()
        var seen = Set<String>()
        for bot in store.bots {
            seen.insert(bot.id)
            let status = bot.status.wire
            let entry = store.botLatestJournal[bot.id]
            if var t = tracked[bot.id] {
                guard FondationBotText.isLive(status) else { end(bot.id, status: status); continue }
                // Waiting on a card: the last action ran already, the headline says what waits.
                let action = status == "waiting_approval" ? ""
                    : entry.flatMap { $0.id == t.startEntryId ? nil : Self.actionLine($0) } ?? t.sent.action
                guard status != t.sent.status || action != t.sent.action, t.throttle.allow(now) else { continue }
                let state = FondationBotAttributes.ContentState(status: status, action: action, updatedAt: now)
                t.sent = state
                tracked[bot.id] = t
                let id = t.activityId, content = Self.content(state)
                Task.detached { await Self.find(id)?.update(content) }
            } else if status == "working" {
                // iOS starts an activity only from the foreground: wait for it instead of failing
                // every second.
                guard !failedStart.contains(bot.id), UIApplication.shared.applicationState == .active else { continue }
                if let old = ended.removeValue(forKey: bot.id) {
                    Task.detached { await Self.find(old)?.end(nil, dismissalPolicy: .immediate) }
                }
                let state = FondationBotAttributes.ContentState(status: status, action: "", updatedAt: now)
                let attrs = FondationBotAttributes(botId: bot.id, botName: bot.name.isEmpty ? "Bot" : bot.name)
                do {
                    let a = try Activity.request(attributes: attrs, content: Self.content(state))
                    var t = Tracked(activityId: a.id, sent: state, startEntryId: entry?.id)
                    _ = t.throttle.allow(now)
                    tracked[bot.id] = t
                } catch {
                    failedStart.insert(bot.id)
                    AccountRelayTunnel.appendDiagnostic("[bot-activity] request failed: \(FondationErrorText.describe(error))")
                }
            } else {
                failedStart.remove(bot.id)
            }
        }
        // Deleted (bot.deleted), or another machine now: the activity has no bot behind it.
        for id in tracked.keys where !seen.contains(id) { end(id, status: nil) }
        failedStart.formIntersection(seen)
    }

    private func end(_ botId: String, status: String?) {
        guard let t = tracked.removeValue(forKey: botId) else { return }
        let id = t.activityId
        guard let status else {
            Task.detached { await Self.find(id)?.end(nil, dismissalPolicy: .immediate) }
            return
        }
        ended[botId] = id
        let final = ActivityContent(state: FondationBotAttributes.ContentState(status: status, action: t.sent.action), staleDate: nil)
        Task.detached { await Self.find(id)?.end(final, dismissalPolicy: .after(.now.addingTimeInterval(5 * 60))) }
    }

    nonisolated private static func content(_ s: FondationBotAttributes.ContentState) -> ActivityContent<FondationBotAttributes.ContentState> {
        ActivityContent(state: s, staleDate: s.updatedAt.addingTimeInterval(30 * 60))
    }

    /// Tool and the app the daemon judged (`target.app`, a bundle id): nothing else of the target.
    nonisolated static func actionLine(_ e: BotJournalEntry) -> String {
        var app: String?
        if case .object(let o) = e.target, case .string(let s)? = o["app"] { app = s }
        return FondationBotText.actionLine(tool: e.tool, app: app)
    }

    /// Activity is not Sendable: each task looks it up by id instead of capturing it.
    nonisolated private static func find(_ id: String) -> Activity<FondationBotAttributes>? {
        Activity<FondationBotAttributes>.activities.first { $0.id == id }
    }

    // MARK: Notifications

    /// A notice about a bot's home thread, worded for the bot. Other notices come back unchanged.
    static func notice(for d: NoticeDraft, store: FondationStoreViewModel) async -> NoticeDraft {
        guard let tid = d.threadId, let bot = store.bots.first(where: { $0.homeThreadId == tid }) else { return d }
        var out = d
        switch d.category {
        case .approval:
            // The card the notification is about: its id goes with it (Approve / Deny answer it
            // and no other). No page in time: the notice is marked as a card with no id, and a
            // tap on it answers nothing.
            guard let card = await page(base: store.baseURL, threadId: tid)?.items.last(where: Self.isOpenCard),
                  let rid = card.kind.requestId else {
                out.occurrence = FondationBotNotice.cardOccurrence("")
                return out
            }
            out.occurrence = FondationBotNotice.cardOccurrence(rid)
            // Design v4: the bot's name as the title.
            let name = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
            out.title = name.isEmpty ? "Your bot" : name
            if rid.hasPrefix("botreq_") {
                out.body = FondationBotText.approvalBody(cardTitle: card.kind.title)
            }
        case .turnFinished:
            out.title = bot.name.isEmpty ? d.title : bot.name
            out.body = FondationBotText.finishedBody(botName: bot.name, report: await report(base: store.baseURL, threadId: tid))
        default:
            break
        }
        return out
    }

    /// `userInfo` of a system notification about a card in a bot's home thread: `botCard`, and
    /// the card it answers when known.
    nonisolated static func userInfo(_ r: NoticeRecord) -> [String: String] {
        guard r.occurrence?.hasPrefix(FondationBotNotice.cardOccurrence("")) == true else { return [:] }
        var info = ["botCard": "1"]
        if let rid = FondationBotNotice.cardRequestId(occurrence: r.occurrence) { info["requestId"] = rid }
        return info
    }

    /// Go / Not now from a notification bound to a card: that card while it is open, never another
    /// one. Go answers approve_session (the rest of the task) and counts toward "Always allow".
    static func respond(threadId: String, requestId: String, approve: Bool) async {
        let base = shared.store?.baseURL ?? MobileActiveEnvironment.launchURL()
        guard let items = await page(base: base, threadId: threadId)?.items else {
            postQuiet("Could not reach your Mac", "Your answer was not sent. Open Fondation to answer the card.")
            return
        }
        let open = items.filter(isOpenCard).compactMap(\.kind.requestId)
        guard let rid = FondationBotNotice.cardToAnswer(notified: requestId, open: open) else {
            postQuiet("Card already resolved", "Nothing was sent.")
            return
        }
        let decision: Any = approve ? "approve_session" : ["deny": ["feedback": NSNull()]]
        if approve, let card = items.first(where: { $0.kind.requestId == rid }),
           let bot = shared.store?.bots.first(where: { $0.homeThreadId == threadId }),
           let app = BotApprovalCardText.targetApp(card) {
            BotGoCounter().recordGo(botId: bot.id, bundleId: app, requestId: rid,
                                    alreadyAllowed: BotApprovalCardText.isAllowed(app, bot: bot))
        }
        let body: [String: Any] = ["idempotency_key": "k_\(UUID().uuidString)",
                                   "command": ["type": "respond_approval", "thread_id": threadId, "request_id": rid, "decision": decision]]
        if !(await post(base: base, path: "api/dispatch", body: try? JSONSerialization.data(withJSONObject: body))) {
            postQuiet("Could not reach your Mac", "Your answer was not sent. Open Fondation to answer the card.")
        }
        if let store = shared.store { await store.refreshShell() }
    }

    /// A card notification without its card id (posted before this version, or with no page in
    /// time): it answers nothing.
    static func refuseUnboundCard() {
        postQuiet("Open Fondation to answer", "This notification is not tied to one card, so nothing was sent.")
    }

    private static func isOpenCard(_ i: TurnItem) -> Bool {
        i.kind.type == "approval_request" && i.kind.requestId != nil && i.kind.decision == nil
    }

    /// The report of the turn that just finished, only when the user typed what started it.
    private static func report(base: URL, threadId: String) async -> String? {
        guard let (page, raw) = await pageWithRaw(base: base, threadId: threadId) else { return nil }
        let senders = Set(raw.compactMap { item -> String? in
            guard let kind = item["kind"] as? [String: Any], let s = kind["sender"], !(s is NSNull) else { return nil }
            return item["id"] as? String
        })
        let items = page.items.map {
            FondationBotTimelineItem(runId: $0.runId, type: $0.kind.type, text: $0.kind.text,
                                     fromUser: $0.kind.type == "user_message" && !senders.contains($0.id))
        }
        return FondationBotNotice.reportLine(items, runId: page.thread.runState.runId)
    }

    private static func page(base: URL, threadId: String) async -> TimelinePage? {
        await pageWithRaw(base: base, threadId: threadId)?.0
    }

    private static func pageWithRaw(base: URL, threadId: String) async -> (TimelinePage, [[String: Any]])? {
        var req = URLRequest(url: base.appendingPathComponent("api/threads/\(threadId)"))
        req.timeoutInterval = requestTimeout
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let page = try? JSONDecoder().decode(TimelinePage.self, from: data) else { return nil }
        let raw = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        return (page, raw)
    }

    private static func post(base: URL, path: String, body: Data?) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = requestTimeout
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return false }
        return (200..<300).contains(code)
    }

    private static func postQuiet(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.interruptionLevel = .passive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "bot.card.\(UUID().uuidString)", content: c, trigger: nil))
    }
}
