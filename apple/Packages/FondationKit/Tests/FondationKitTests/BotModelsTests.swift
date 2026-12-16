import CoreGraphics
import Foundation
import Testing
@testable import FondationKit

/// Bot models and live events, decoded from the JSON the daemon sends (`crates/fondation-bots`).
@MainActor
struct BotModelsTests {
    static let botJSON = #"""
    {"id":"bot_1","name":"Scout","avatar":"S","persona":"p",
     "engine":{"kind":"provider","providerInstanceId":"claude","model":"opus"},
     "mode":"auto","workspace":{"kind":"session"},
     "policy":{"allowedApps":["com.apple.Safari"],"allowedFolders":["/tmp"],"approvalTimeoutSecs":1800,"autoResume":true},
     "limits":{"maxTurnSecs":1800,"maxActionsPerTurn":300,"maxCostUsdPerDay":5.0},
     "homeThreadId":"thr_1","status":"waiting_approval","statusReason":null,
     "createdAt":10,"updatedAt":20,"pending":2,"screenHolder":"bot_1"}
    """#

    static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    @Test func decodesBotFromDaemonJSON() throws {
        let b = try Self.decode(Bot.self, Self.botJSON)
        #expect(b.id == "bot_1")
        #expect(b.name == "Scout")
        #expect(b.engine == BotEngineDTO(kind: "provider", providerInstanceId: "claude", model: "opus"))
        #expect(b.mode == .auto)
        #expect(b.status == .waitingApproval)
        #expect(b.policy.allowedApps == ["com.apple.Safari"])
        #expect(b.policy.approvalTimeoutSecs == 1800)
        #expect(b.limits.maxActionsPerTurn == 300)
        #expect(b.homeThreadId == "thr_1")
        #expect(b.pending == 2)
        #expect(b.screenHolder == "bot_1")
    }

    @Test func botDecodingToleratesUnknownValuesAndFields() throws {
        let json = #"""
        {"id":"bot_2","name":"N","engine":{"kind":"vm_engine","extra":1},"mode":"turbo",
         "status":"hibernating","homeThreadId":"t","createdAt":1,"updatedAt":1,"newField":{"x":1}}
        """#
        let b = try Self.decode(Bot.self, json)
        #expect(b.status == .unknown("hibernating"))
        #expect(b.mode == .unknown("turbo"))
        #expect(b.engine.kind == "vm_engine")
        #expect(b.pending == nil)
        #expect(b.policy.approvalTimeoutSecs == 1800)
        #expect(b.policy.autoResume)
        #expect(b.limits.maxTurnSecs == 1800)
        #expect(b.status.label == "Hibernating")
    }

    @Test func statusLabelsMatchSpec() {
        #expect(BotStatus.idle.label == "Idle")
        #expect(BotStatus.waitingApproval.label == "Needs your OK")
        #expect(BotStatus.paused.label == "Paused")
        #expect(BotStatus.blocked.label == "Blocked")
        #expect(BotStatus.working.label == "Working")
        #expect(BotStatus.stopped.label == "Stopped")
    }

    @Test func templatesHaveSpecTitles() throws {
        #expect(BotTemplate.assistant.title == "Assistant")
        #expect(BotTemplate.opsNight.title == "Ops at night")
        #expect(BotTemplate.appOperator.title == "App operator")
        #expect(BotTemplate.empty.title == "Empty")
        #expect(BotTemplate.allCases == [.assistant, .opsNight, .appOperator, .empty])
        let data = try JSONEncoder().encode([BotTemplate.opsNight, .appOperator])
        #expect(String(decoding: data, as: UTF8.self) == #"["ops_night","app_operator"]"#)
    }

    @Test func modesHaveTitlesAndWireNames() throws {
        #expect(BotMode.supervised.title == "Supervised")
        #expect(BotMode.auto.title == "Auto")
        #expect(BotMode.fullAccess.title == "Full access")
        let data = try JSONEncoder().encode(BotMode.fullAccess)
        #expect(String(decoding: data, as: UTF8.self) == #""full_access""#)
    }

    @Test func createRequestMatchesDaemonShape() throws {
        let req = BotCreateRequest(name: "Scout", avatar: "S", template: .opsNight,
                                   engine: BotEngineDTO(kind: "provider", providerInstanceId: "claude", model: "opus"))
        let v = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(req)) as? [String: Any])
        #expect(v["name"] as? String == "Scout")
        #expect(v["template"] as? String == "ops_night")
        let engine = try #require(v["engine"] as? [String: Any])
        #expect(engine["kind"] as? String == "provider")
        #expect(engine["providerInstanceId"] as? String == "claude")
        #expect(engine["model"] as? String == "opus")
        #expect(engine["vendor"] == nil)
    }

    @Test func journalEntryDecodesWithoutThumb() throws {
        let json = #"""
        {"id":"jrn_1","botId":"bot_1","inboxId":"inb_1","tool":"click","target":{"x":10,"y":20,"app":"Safari"},
         "decision":"auto","outcome":"ok","durationMs":42,"thumbPath":null,"createdAt":99}
        """#
        let e = try Self.decode(BotJournalEntry.self, json)
        #expect(e.id == "jrn_1")
        #expect(e.inboxId == "inb_1")
        #expect(e.decision == .auto)
        #expect(e.outcome == .ok)
        #expect(e.durationMs == 42)
        #expect(e.thumbPath == nil)
        #expect(!e.hasThumb)
        #expect(e.target["app"] == .string("Safari"))
    }

    @Test func journalVocabularyIncludesLeaseAndStop() throws {
        let rows = [("blocked", "screen_busy"), ("auto", "stopped"), ("approved_session", "user_took_control"), ("magic", "exploded")]
        let decoded = try rows.map { d, o in
            try Self.decode(BotJournalEntry.self, #"{"id":"j","botId":"b","inboxId":"i","tool":"t","target":null,"decision":"\#(d)","outcome":"\#(o)","durationMs":0,"thumbPath":"/x.jpg","createdAt":1}"#)
        }
        #expect(decoded[0].decision == .blocked)
        #expect(decoded[0].outcome == .screenBusy)
        #expect(decoded[1].outcome == .stopped)
        #expect(decoded[2].decision == .approvedSession)
        #expect(decoded[2].outcome == .userTookControl)
        #expect(decoded[3].decision == .unknown("magic"))
        #expect(decoded[3].outcome == .unknown("exploded"))
        #expect(decoded[0].hasThumb)
    }

    @Test func inboxEntryDecodesOriginAndRelaunch() throws {
        let json = #"""
        {"id":"inb_2","botId":"bot_1","source":"schedule","sourceRef":"sch_1","coalesceKey":null,"body":"b",
         "state":"pending","createdAt":1,"startedAt":null,"finishedAt":null,"relaunchOf":"inb_1","origin":"webhook"}
        """#
        let e = try Self.decode(BotInboxEntry.self, json)
        #expect(e.source == .schedule)
        #expect(e.state == .pending)
        #expect(e.origin == .webhook)
        #expect(e.relaunchOf == "inb_1")
        let old = try Self.decode(BotInboxEntry.self, #"{"id":"i","botId":"b","source":"carrier_pigeon","body":"","state":"queued","createdAt":1}"#)
        #expect(old.origin == .local)
        #expect(old.source == .unknown("carrier_pigeon"))
        #expect(old.state == .unknown("queued"))
    }

    @Test func botDetailDecodes() throws {
        let json = #"{"bot":\#(Self.botJSON),"pending":[{"id":"i","botId":"bot_1","source":"app","body":"x","state":"running","createdAt":1}],"active":{"inboxId":"i","actions":3},"screenHolder":null}"#
        let d = try Self.decode(BotDetail.self, json)
        #expect(d.bot.id == "bot_1")
        #expect(d.pending.count == 1)
        #expect(d.active?.inboxId == "i")
        #expect(d.active?.actions == 3)
        #expect(d.screenHolder == nil)
    }

    @Test func helperStatusAndTestDecode() throws {
        let s = try Self.decode(BotHelperStatus.self, #"{"running":true,"accessibility":true,"screenRecording":false,"version":"1.0"}"#)
        #expect(s.running && s.accessibility == true && s.screenRecording == false && s.version == "1.0")
        let off = try Self.decode(BotHelperStatus.self, #"{"running":false}"#)
        #expect(!off.running && off.accessibility == nil)
        let t = try Self.decode(BotHelperTestResult.self, #"{"axOk":true,"nodes":12,"screenshotOk":true,"width":1280}"#)
        #expect(t.axOk && t.nodes == 12 && t.screenshotOk && t.width == 1280)
    }

    @Test func approvalPreviewFieldsDecode() throws {
        let json = #"""
        {"id":"itm_botreq_1","thread_id":"thr_1","run_id":"run_1","ordinal":4,"created_at_ms":1,"updated_at_ms":1,
         "kind":{"type":"approval_request","request_id":"botreq_1","title":"Click","command":"click Save",
                 "hook_digest":null,"subagent_name":"Scout","decision":null,
                 "preview_path":"/api/bots/bot_a/cards/botreq_1/preview","preview_target":[0.5,0.25,0.1,0.1]}}
        """#
        let item = try Self.decode(TurnItem.self, json)
        #expect(item.kind.previewPath == "/api/bots/bot_a/cards/botreq_1/preview")
        #expect(item.kind.previewTarget == [0.5, 0.25, 0.1, 0.1])
        let plain = try Self.decode(TurnItem.self, #"{"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"approval_request","request_id":"q","title":"Run"}}"#)
        #expect(plain.kind.previewPath == nil)
        #expect(plain.kind.previewTarget == nil)
    }

    @Test func previewRingRectScalesToImage() {
        #expect(previewRingRect(target: [0.5, 0.25, 0.1, 0.1], in: CGSize(width: 1280, height: 800)) == CGRect(x: 640, y: 200, width: 128, height: 80))
        #expect(previewRingRect(target: [0.5, 0.25], in: CGSize(width: 1280, height: 800)) == .zero)
    }

    @Test func previewURLJoinsTheDaemonPath() {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7433")!)
        #expect(store.botPreviewURL("/api/bots/bot_a/cards/r1/preview").absoluteString == "http://127.0.0.1:7433/api/bots/bot_a/cards/r1/preview")
        #expect(store.botThumbURL("jrn_1").absoluteString == "http://127.0.0.1:7433/api/bots/journal/jrn_1/thumb")
    }

    @Test func unreadBadgeComesFromHomeThread() throws {
        let bot = try Self.decode(Bot.self, Self.botJSON)
        let thread = try Self.decode(ThreadSummary.self, #"""
        {"id":"thr_1","project_id":"prj_bot_bot_1","title":"Scout","provider_instance_id":"claude","runtime_mode":"auto",
         "interaction_mode":"default","run_state":{"kind":"awaiting_input"},"last_seq":7,"pending_approvals":3,
         "diff_added":0,"diff_removed":0,"updated_at_ms":1}
        """#)
        let item = BotSidebarItem.make(bot: bot, homeThread: thread)
        #expect(item.id == "bot_1")
        #expect(item.avatar == "S")
        #expect(item.name == "Scout")
        #expect(item.status == .waitingApproval)
        #expect(item.unread == 3)
        #expect(BotSidebarItem.make(bot: bot, homeThread: nil).unread == 0)
    }

    @Test func botProjectsAreHidden() {
        #expect(isBotProject("prj_bot_bot_1"))
        #expect(!isBotProject("prj_123"))
    }

    // Live events: sequence 0, never in the event log (Task 13).

    @Test func botUpdatedEventChangesStatusInPlace() throws {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.bots = [try Self.decode(Bot.self, Self.botJSON)]
        let known = store.applyBotEvent("bot.updated", ["type": "bot.updated", "bot_id": "bot_1", "status": "blocked", "status_reason": "permission_missing"])
        #expect(known)
        #expect(store.bots[0].status == .blocked)
        #expect(store.bots[0].statusReason == "permission_missing")
        _ = store.applyBotEvent("bot.updated", ["type": "bot.updated", "bot_id": "bot_1", "status": "idle", "status_reason": NSNull()])
        #expect(store.bots[0].status == .idle)
        #expect(store.bots[0].statusReason == nil)
        #expect(!store.applyBotEvent("thread_upserted", [:]))
    }

    @Test func stopAndScreenEventsUpdateTheStore() throws {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.bots = [try Self.decode(Bot.self, Self.botJSON)]
        _ = store.applyBotEvent("bots.stopped", ["type": "bots.stopped", "stopped": true])
        #expect(store.botsStopped)
        _ = store.applyBotEvent("bots.screen", ["type": "bots.screen", "bot_id": NSNull()])
        #expect(store.botScreenHolder == nil)
        #expect(store.bots[0].screenHolder == nil)
        _ = store.applyBotEvent("bots.screen", ["type": "bots.screen", "bot_id": "bot_1"])
        #expect(store.botScreenHolder == "bot_1")
        #expect(store.bots[0].screenHolder == "bot_1")
        _ = store.applyBotEvent("bots.stopped", ["type": "bots.stopped", "stopped": false])
        #expect(!store.botsStopped)
    }

    @Test func journalEventKeepsTheLatestEntryPerBot() throws {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        let entry: [String: Any] = ["id": "jrn_9", "botId": "bot_1", "inboxId": "inb_1", "tool": "screenshot", "target": NSNull(),
                                    "decision": "auto", "outcome": "screen_busy", "durationMs": 3, "thumbPath": NSNull(), "createdAt": 5]
        _ = store.applyBotEvent("bot.journal", ["type": "bot.journal", "bot_id": "bot_1", "entry": entry])
        #expect(store.botLatestJournal["bot_1"]?.id == "jrn_9")
        #expect(store.botLatestJournal["bot_1"]?.outcome == .screenBusy)
    }
}
