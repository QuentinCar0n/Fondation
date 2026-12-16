import ActivityKit
import FondationKit
import FondationWidgetCore
import Foundation

// Bots on the iPhone, outside the bots screens:
// - Live Activity of each bot at work: it starts when the bot goes to `working`, follows every
//   `bot.journal` event (tool and short app name only), and ends on `idle`, `stopped`, `blocked`
//   or when the bot is deleted. Updates stay a few seconds apart (iOS update budget). Its Stop
//   button is the global stop (BotStopAllIntent through FondationBotBridge.stopAll).
// - Notifications of a bot's home thread (MSNotifier): a card reads "<bot> needs your OK" with
//   "<tool> in <app>" and the existing Approve / Deny actions; a finished turn shows the bot's
//   name and the first line of its report. Never the card detail, typed text or field values.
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
    private var tracked: [String: Tracked] = [:]
    private var task: Task<Void, Never>?
    private var clearedStale = false

    func start(_ store: FondationStoreViewModel) {
        FondationBotBridge.stopAll = { [weak self, weak store] in
            // Not connected: the request fails and nothing changes; the bots list still offers Stop all.
            guard let store else { return }
            await store.stopAllBots()
            self?.sync(store)
        }
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.sync(store)
                try? await Task.sleep(for: .seconds(1))
            }
        }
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
                let action = entry.flatMap { $0.id == t.startEntryId ? nil : Self.actionLine($0) } ?? t.sent.action
                guard status != t.sent.status || action != t.sent.action, t.throttle.allow(now) else { continue }
                let state = FondationBotAttributes.ContentState(status: status, action: action, updatedAt: now)
                t.sent = state
                tracked[bot.id] = t
                let id = t.activityId, content = Self.content(state)
                Task.detached { await Self.find(id)?.update(content) }
            } else if status == "working" {
                let state = FondationBotAttributes.ContentState(status: status, action: "", updatedAt: now)
                let attrs = FondationBotAttributes(botId: bot.id, botName: bot.name.isEmpty ? "Bot" : bot.name)
                do {
                    let a = try Activity.request(attributes: attrs, content: Self.content(state))
                    var t = Tracked(activityId: a.id, sent: state, startEntryId: entry?.id)
                    _ = t.throttle.allow(now)
                    tracked[bot.id] = t
                } catch {
                    AccountRelayTunnel.appendDiagnostic("[bot-activity] request failed: \(error.localizedDescription)")
                }
            }
        }
        // Deleted (bot.deleted), or another machine now: the activity has no bot behind it.
        for id in tracked.keys where !seen.contains(id) { end(id, status: nil) }
    }

    private func end(_ botId: String, status: String?) {
        guard let t = tracked.removeValue(forKey: botId) else { return }
        let id = t.activityId
        guard let status else {
            Task.detached { await Self.find(id)?.end(nil, dismissalPolicy: .immediate) }
            return
        }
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
            // Only a bot card (`botreq_` id) is worded as one; its Approve / Deny go through
            // respond_approval like any card, and the daemon hands them to the waiting bot.
            let card = await MSNotificationActions.openRequest(base: store.baseURL, threadId: tid, type: "approval_request")
            guard let rid = card?.kind.requestId, rid.hasPrefix("botreq_") else { return d }
            out.title = FondationBotText.approvalTitle(botName: bot.name)
            out.body = FondationBotText.approvalBody(cardTitle: card?.kind.title)
        case .turnFinished:
            out.title = bot.name.isEmpty ? d.title : bot.name
            out.body = FondationBotText.reportBody(await lastReport(base: store.baseURL, threadId: tid))
        default:
            break
        }
        return out
    }

    /// The bot's last message in its home thread: its report of the turn.
    private static func lastReport(base: URL, threadId: String) async -> String? {
        guard let (data, resp) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/threads/\(threadId)")),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let page = try? JSONDecoder().decode(TimelinePage.self, from: data) else { return nil }
        return page.items.last { $0.kind.type == "assistant_message" }?.kind.text
    }
}
