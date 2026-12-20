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
        #expect(BotStatus.idle.label == "Sleeping")
        #expect(BotStatus.waitingApproval.label == "Needs you")
        #expect(BotStatus.paused.label == "Paused")
        #expect(BotStatus.blocked.label == "Needs you")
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

    @Test func createRequestSendsPersonaAndModeOnlyWhenSet() throws {
        let engine = BotEngineDTO.provider("claude", model: "opus")
        let plain = BotCreateRequest(name: "Scout", avatar: "", template: .assistant, engine: engine)
        let p = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        #expect(p["persona"] == nil)
        #expect(p["mode"] == nil)
        let custom = BotCreateRequest(name: "Scout", avatar: "", template: .assistant, engine: engine,
                                      persona: "Be brief.", mode: .fullAccess)
        let c = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(custom)) as? [String: Any])
        #expect(c["persona"] as? String == "Be brief.")
        #expect(c["mode"] as? String == "full_access")
    }

    /// Same values as `crates/fondation-bots/src/templates.rs` and SPEC 8.1.
    @Test func templatePresetsMatchDaemon() {
        #expect(BotTemplate.assistant.presetMode == .auto)
        #expect(BotTemplate.assistant.presetApps == ["com.apple.Safari", "com.apple.mail", "com.apple.iCal", "com.apple.finder", "com.apple.Notes"])
        #expect(BotTemplate.opsNight.presetMode == .auto)
        #expect(BotTemplate.opsNight.presetApps == ["com.apple.Terminal", "com.apple.dt.Xcode", "com.apple.iphonesimulator"])
        #expect(BotTemplate.appOperator.presetMode == .supervised)
        #expect(BotTemplate.appOperator.presetApps.isEmpty)
        #expect(BotTemplate.empty.presetPersona.isEmpty)
        // Full strings: a drift would make the sheet send the template persona as a custom one.
        #expect(BotTemplate.assistant.presetPersona == "You are a personal assistant running on the user's Mac. You triage mail, manage the calendar, take notes and keep files tidy. You stay concise and ask before doing anything irreversible.")
        #expect(BotTemplate.opsNight.presetPersona == "You are a night ops agent. You run builds, tests and simulators while the user is away, watch for failures and leave a clear report of what passed, what failed and what you changed.")
        #expect(BotTemplate.appOperator.presetPersona == "You operate desktop apps on behalf of the user, one step at a time. You look at the screen before each action and describe what you are about to do. You only touch apps the user has explicitly allowed.")
        #expect(BotTemplate.allCases.map(\.title) == ["Assistant", "Ops at night", "App operator", "Empty"])
    }

    @Test func globalSettingsFallBackToDaemonDefaults() {
        #expect(BotsKV.neverCaptureList(nil) == BotsKV.defaultNeverCapture)
        #expect(BotsKV.neverCaptureList(Data("[\"com.a\"]".utf8)) == ["com.a"])
        #expect(BotsKV.neverCaptureList(Data("[]".utf8)).isEmpty)
        #expect(BotsKV.neverCaptureList(Data("7".utf8)) == BotsKV.defaultNeverCapture)
        #expect(BotsKV.journalRetentionDays(nil) == 14)
        #expect(BotsKV.journalRetentionDays(Data("30".utf8)) == 30)
        #expect(BotsKV.journalRetentionDays(Data("\"x\"".utf8)) == 14)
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

    // Fix round 1.

    static func store() -> FondationStoreViewModel {
        FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
    }

    static func deltaFrame(_ event: String) -> String {
        #"{"protocol_version":2,"request_id":null,"payload":{"frame":"event_delta","seq":0,"event":\#(event)}}"#
    }

    @Test func nullOrScalarJournalEntryIsIgnored() async throws {
        let store = Self.store()
        for entry in ["null", "\"x\"", "3", "[1]"] {
            await store.handleWireFrameJSON(Self.deltaFrame(#"{"type":"bot.journal","bot_id":"bot_1","entry":\#(entry)}"#))
        }
        #expect(store.botLatestJournal.isEmpty)
        #expect(store.applyBotEvent("bot.journal", ["type": "bot.journal", "bot_id": "bot_1", "entry": NSNull()]))
        #expect(store.applyBotEvent("bot.journal", ["type": "bot.journal", "bot_id": "bot_1", "entry": "text"]))
        #expect(store.botLatestJournal.isEmpty)
    }

    @Test func sequenceZeroFramesReachTheBots() async throws {
        let store = Self.store()
        store.bots = [try Self.decode(Bot.self, Self.botJSON)]
        await store.handleWireFrameJSON(Self.deltaFrame(#"{"type":"bot.updated","bot_id":"bot_1","status":"paused","status_reason":null}"#))
        #expect(store.bots[0].status == .paused)
        await store.handleWireFrameJSON(Self.deltaFrame(#"{"type":"bots.stopped","stopped":true}"#))
        #expect(store.botsStopped)
    }

    @Test func deletedEventRemovesTheBotItsJournalAndHolder() async throws {
        let store = Self.store()
        var other = try Self.decode(Bot.self, Self.botJSON.replacingOccurrences(of: #""id":"bot_1""#, with: #""id":"bot_2""#))
        other.screenHolder = "bot_1"
        store.bots = [try Self.decode(Bot.self, Self.botJSON), other]
        store.botScreenHolder = "bot_1"
        _ = store.applyBotEvent("bot.journal", ["type": "bot.journal", "bot_id": "bot_1",
                                                "entry": ["id": "j", "botId": "bot_1", "decision": "auto", "outcome": "ok"]])
        await store.handleWireFrameJSON(Self.deltaFrame(#"{"type":"bot.deleted","bot_id":"bot_1"}"#))
        #expect(store.bots.map(\.id) == ["bot_2"])
        #expect(store.botLatestJournal["bot_1"] == nil)
        #expect(store.botScreenHolder == nil)
        #expect(store.bots[0].screenHolder == nil)
        // Same event with the camelCase key: the other bot keeps a holder that is not the deleted one.
        store.botScreenHolder = "bot_2"
        _ = store.applyBotEvent("bot.deleted", ["type": "bot.deleted", "botId": "bot_9"])
        #expect(store.bots.map(\.id) == ["bot_2"])
        #expect(store.botScreenHolder == "bot_2")
    }

    @Test func environmentSwitchClearsBots() throws {
        let store = Self.store()
        store.bots = [try Self.decode(Bot.self, Self.botJSON)]
        store.botsStopped = true
        store.botScreenHolder = "bot_1"
        _ = store.applyBotEvent("bot.journal", ["type": "bot.journal", "bot_id": "bot_1", "entry": ["id": "j"]])
        store.requestBotsRefresh()
        let before = store.botsGeneration
        store.reconnect(to: URL(string: "http://192.0.2.2:7433")!) // another machine: the same Mac daemon on another port is kept (#8)
        #expect(store.bots.isEmpty)
        #expect(!store.botsStopped)
        #expect(store.botScreenHolder == nil)
        #expect(store.botLatestJournal.isEmpty)
        #expect(store.botsRefreshTask == nil)
        #expect(store.botsGeneration > before)
        store.stopSync()
    }

    @Test func missingBotsRouteIsAnEmptyList() throws {
        #expect(FondationStoreViewModel.botsList(code: 404, data: Data()) == [])
        #expect(FondationStoreViewModel.botsList(code: 0, data: Data()) == nil)
        #expect(FondationStoreViewModel.botsList(code: 500, data: Data()) == nil)
        let one = try #require(FondationStoreViewModel.botsList(code: 200, data: Data("[\(Self.botJSON), 7]".utf8)))
        #expect(one.map(\.id) == ["bot_1"])
    }

    @Test func staleBotListIsDropped() throws {
        let store = Self.store()
        let older = store.nextBotsGeneration()
        let newer = store.nextBotsGeneration()
        let fresh = [try Self.decode(Bot.self, Self.botJSON)]
        #expect(store.applyBotsList(fresh, generation: newer))
        #expect(!store.applyBotsList([], generation: older))
        #expect(store.bots.map(\.id) == ["bot_1"])
    }

    @Test func botsStateRouteGivesStopAndHolder() throws {
        let store = Self.store()
        store.bots = [try Self.decode(Bot.self, Self.botJSON)]
        #expect(store.applyBotsState(code: 200, data: Data(#"{"stopped":true,"screenHolder":"bot_7"}"#.utf8)))
        #expect(store.botsStopped)
        #expect(store.botScreenHolder == "bot_7")
        #expect(store.bots[0].screenHolder == "bot_7")
        #expect(store.applyBotsState(code: 200, data: Data(#"{"stopped":false,"screenHolder":null}"#.utf8)))
        #expect(!store.botsStopped)
        #expect(store.botScreenHolder == nil)
        // Older daemon: 404 asks for the KV fallback, a failed request changes nothing.
        store.botsStopped = true
        #expect(!store.applyBotsState(code: 404, data: Data()))
        #expect(store.applyBotsState(code: 0, data: Data()))
        #expect(store.botsStopped)
        store.applyStoppedKV(code: 404, data: Data())
        #expect(!store.botsStopped)
        store.applyStoppedKV(code: 200, data: Data("true".utf8))
        #expect(store.botsStopped)
        store.applyStoppedKV(code: 0, data: Data())
        #expect(store.botsStopped)
    }

    @Test func malformedPreviewTargetKeepsTheItem() throws {
        for target in [#"{"x":1}"#, "[0.1,null,0.2,0.3]", "\"wide\"", "[0.1,0.2]"] {
            let item = try Self.decode(TurnItem.self, #"{"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"approval_request","request_id":"q","title":"Click","preview_path":"/api/bots/b/cards/q/preview","preview_target":\#(target)}}"#)
            #expect(item.kind.previewTarget == nil, "target \(target)")
            #expect(item.kind.previewPath != nil)
        }
    }

    @Test func onlyCardPreviewPathsAreFetched() {
        #expect(isBotPreviewPath("/api/bots/bot_a/cards/botreq_1/preview"))
        #expect(isBotPreviewPath("api/bots/bot_a/cards/botreq-1/preview"))
        #expect(!isBotPreviewPath("/api/bots/bot_a/memory"))
        #expect(!isBotPreviewPath("/api/bots/../cards/x/preview"))
        #expect(!isBotPreviewPath("/api/bots/a/cards/b/preview?x=1"))
        #expect(!isBotPreviewPath("https://evil.example/api/bots/a/cards/b/preview"))
    }

    @Test func invalidPatchIsRefusedWithoutCrashing() async {
        let store = Self.store()
        struct NotJSON {}
        #expect(await store.updateBot("bot_1", patch: ["mode": NotJSON()]) == "Invalid change")
    }

    @Test func helperStatusReadsInputMonitoringAndThumbFlag() throws {
        let s = try Self.decode(BotHelperStatus.self, #"{"running":true,"inputMonitoring":false}"#)
        #expect(s.inputMonitoring == false)
        #expect(try Self.decode(BotHelperStatus.self, #"{"running":true}"#).inputMonitoring == nil)
        let e = try Self.decode(BotJournalEntry.self, #"{"id":"j","hasThumb":true}"#)
        #expect(e.hasThumb)
        #expect(e.thumbPath == nil)
    }

    /// M18: a second DELETE answers 404, which still means the bot is gone.
    @Test func botDeleteTreatsNotFoundAsDone() {
        #expect(FondationStoreViewModel.botDeleteSucceeded(204))
        #expect(FondationStoreViewModel.botDeleteSucceeded(200))
        #expect(FondationStoreViewModel.botDeleteSucceeded(404))
        #expect(!FondationStoreViewModel.botDeleteSucceeded(409))
        #expect(!FondationStoreViewModel.botDeleteSucceeded(0))
        #expect(!FondationStoreViewModel.botDeleteSucceeded(500))
    }
}
