import Foundation
import Testing
@testable import FondationKit

/// Queue or Steer decided by the daemon (#11): the decision the daemon answers, the label lookup
/// and the one-time import of an app's old local choice.
@MainActor
struct FollowUpRoutingTests {
    /// The agent never got a steer: the daemon queued it, and the line says so without a switch.
    @MainActor @Test func aSteerNobodyReadSaysItIsQueued() {
        let steer = FollowUpRecord(clientMsgId: "a", mode: "steer", decidedBy: "user", reason: "", text: "Use staging ")
        let copied = FollowUpRecord(clientMsgId: "b", mode: "steer", decidedBy: "user", reason: "", text: "Run it again", alsoQueued: true)
        let queue = [QueuedTurnDTO(runId: "str_a", text: "Use staging"), QueuedTurnDTO(runId: "b_again", text: "Run it again")]
        #expect(FollowUpLabels.undelivered([steer, copied], queued: queue) == ["a"])
        #expect(FollowUpLabels.undelivered([steer], queued: []).isEmpty)
        for compact in [true, false] {
            #expect(FollowUpLine.steered(steer, unread: true, undelivered: true, live: true, compact: compact)
                == FollowUpLine(text: "Not read, queued"))
        }
    }

    /// Its copy ran: the line above it still says that the agent did not read this one.
    @Test func aSteerNobodyReadStaysNotReadOnceItsCopyRan() {
        let labels = FollowUpLabels()
        labels.set([FollowUpRecord(clientMsgId: "a", mode: "steer", decidedBy: "user", reason: "", text: "Use staging")], thread: "t")
        labels.setQueue([QueuedTurnDTO(runId: "str_a", text: "Use staging")], thread: "t")
        #expect(labels.undelivered["t"] == ["a"] && labels.unread["t"] == nil)
        labels.setQueue([], thread: "t")
        #expect(labels.undelivered["t"] == [] && labels.unread["t"] == ["a"])
        #expect(FollowUpLine.steered(labels.steer(thread: "t", text: "Use staging"), unread: false, missed: true, live: false, compact: true)
            == FollowUpLine(text: "Not read"))
        // While the turn runs it can be queued again, once.
        let lost = labels.steer(thread: "t", text: "Use staging")
        #expect(FollowUpLine.steered(lost, unread: false, missed: true, live: true, compact: true) == FollowUpLine(text: "Not read", canSwitch: true))
        var again = lost
        again?.alsoQueued = true
        #expect(FollowUpLine.steered(again, unread: false, missed: true, live: true, compact: true) == FollowUpLine(text: "Not read, queued"))
    }

    /// The daemon marks the steer and names its copy after it: that holds after a restart of the app and for
    /// a copy whose text was edited.
    @Test func theDaemonSaysThatASteerWasNotRead() throws {
        let json = #"[{"client_msg_id":"a","mode":"steer","decided_by":"user","reason":"","text":"Use staging","at_ms":1,"undelivered":true}]"#
        let records = try JSONDecoder().decode([FollowUpRecord].self, from: Data(json.utf8))
        #expect(records[0].undelivered)
        let labels = FollowUpLabels()
        // The queue is read before the decisions.
        labels.setQueue([QueuedTurnDTO(runId: "str_a_unread", text: "Use staging, please")], thread: "t")
        labels.set(records, thread: "t")
        #expect(labels.undelivered["t"] == ["a"])
    }

    @Test func aMessageQueuedFromAnotherDeviceIsLookedUpOnce() {
        let labels = FollowUpLabels()
        labels.set([FollowUpRecord(clientMsgId: "known", mode: "queue", decidedBy: "rule", reason: "x", text: "a")], thread: "t")
        let queue = [QueuedTurnDTO(runId: "known", text: "a"), QueuedTurnDTO(runId: "other", text: "b")]
        #expect(!labels.hasNews([queue[0]], thread: "t"))
        #expect(labels.hasNews(queue, thread: "t"))
        #expect(!labels.hasNews(queue, thread: "t"))
    }

    @Test func queueStaysAQueueWithAnOldDaemon() {
        #expect(FollowUpSettingValue.queuesOnOldDaemon("queue", oldLocal: nil))
        #expect(FollowUpSettingValue.queuesOnOldDaemon("auto", oldLocal: "queue"))
        #expect(!FollowUpSettingValue.queuesOnOldDaemon("auto", oldLocal: nil))
        #expect(!FollowUpSettingValue.queuesOnOldDaemon("steer", oldLocal: "queue"))
    }

    /// The settings changed on another device while this one is open: they show at once, and a value changed
    /// here and not saved yet stays.
    @Test func aChangeMadeElsewhereShowsAndKeepsWhatIsNotSavedHere() throws {
        let event: [String: Any] = ["type": "settings_updated", "keep_awake_while_working": true, "stream_reasoning": true,
                                    "auto_capture_checkpoints": true, "require_device_approval": false, "worktree_cleanup_after_days": 14,
                                    "preferred_editor": "cursor", "theme": "system", "translucent_sidebar": true,
                                    "default_provider_instance_id": "claude-default", "default_runtime_mode": "auto"]
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        store.applySettingsEvent(event)
        #expect(store.followUpSetting == "auto" && store.settings?.theme == "system")
        store.settings?.theme = "dark"
        store.applySettingsEvent(event.merging(["follow_up_mode": "ask"]) { $1 })
        #expect(store.followUpSetting == "ask")
        #expect(store.settings?.theme == "dark")
        let settings = try #require(store.settings)
        let body = try #require(store.settingsBody(settings))
        #expect(try JSONSerialization.jsonObject(with: body) as? [String: String] == ["theme": "dark"])
        // An event that does not decode changes nothing.
        store.applySettingsEvent(["type": "settings_updated", "theme": 3])
        #expect(store.followUpSetting == "ask")
    }

    /// Another device changed `follow_up_mode` since this copy was read: a save of the theme leaves it alone.
    @Test func aSaveSendsOnlyWhatThisDeviceChanged() throws {
        let json = #"{"keep_awake_while_working":true,"stream_reasoning":true,"auto_capture_checkpoints":true,"require_device_approval":false,"worktree_cleanup_after_days":14,"preferred_editor":"cursor","theme":"system","translucent_sidebar":true,"default_provider_instance_id":"claude-default","default_runtime_mode":"auto","follow_up_mode":"queue"}"#
        let read = try JSONDecoder().decode(ServerSettings.self, from: Data(json.utf8))
        var changed = read
        changed.theme = "dark"
        changed.keepAwakeWhileWorking = false
        func body(_ s: ServerSettings, since: ServerSettings?) throws -> [String: Any]? {
            try JSONSerialization.jsonObject(with: try #require(s.changes(since: since))) as? [String: Any]
        }
        let sent = try body(changed, since: read)
        #expect(sent.map { Set($0.keys) } == ["theme", "keep_awake_while_working"])
        #expect(try body(read, since: read)?.isEmpty == true)
        #expect(try body(read, since: nil)?["follow_up_mode"] as? String == "queue")
    }

    @Test func aDaemonRecordDecodesWithItsReason() throws {
        let json = #"{"client_msg_id":"fu_1","mode":"steer","decided_by":"rule","reason":"about the running task","text":"no, the other file","at_ms":5}"#
        let r = try JSONDecoder().decode(FollowUpRecord.self, from: Data(json.utf8))
        #expect(r.isSteer)
        #expect(r.help == "Steered: about the running task")
        #expect(r.alsoQueued == false && r.startedTurn == false)
    }

    @Test func theLabelFindsTheNewestSteerByTextAndAQueuedMessageByRunId() {
        let labels = FollowUpLabels()
        labels.set([
            FollowUpRecord(clientMsgId: "a", mode: "steer", decidedBy: "rule", reason: "x", text: "also this"),
            FollowUpRecord(clientMsgId: "b", mode: "queue", decidedBy: "fallback", reason: "y", text: "new idea"),
        ], thread: "t1")
        labels.upsert(FollowUpRecord(clientMsgId: "c", mode: "steer", decidedBy: "user", reason: "you chose", text: "also this"), thread: "t1")
        #expect(labels.steer(thread: "t1", text: " also this\n")?.clientMsgId == "c")
        #expect(labels.steer(thread: "t1", text: "new idea") == nil)
        #expect(labels.queued(thread: "t1", runId: "b")?.reason == "y")
        #expect(labels.steer(thread: "t2", text: "also this") == nil)
    }

    @Test func onlyAnExplicitOldChoiceIsImportedAndOnlyOnce() {
        #expect(FollowUpSettingValue.migrated(daemon: nil, oldLocal: "steer") == "steer")
        #expect(FollowUpSettingValue.migrated(daemon: nil, oldLocal: "queue") == "queue")
        #expect(FollowUpSettingValue.migrated(daemon: nil, oldLocal: nil) == nil)
        #expect(FollowUpSettingValue.migrated(daemon: "auto", oldLocal: "steer") == nil)
        #expect(FollowUpSettingValue.migrated(daemon: nil, oldLocal: "bogus") == nil)
    }

    @Test func theSharedSettingRoundTripsAndStaysOutWhenUnset() throws {
        let json = #"{"keep_awake_while_working":true,"stream_reasoning":true,"auto_capture_checkpoints":true,"require_device_approval":false,"worktree_cleanup_after_days":14,"preferred_editor":"cursor","theme":"system","translucent_sidebar":true,"default_provider_instance_id":"claude-default","default_runtime_mode":"auto"}"#
        var s = try JSONDecoder().decode(ServerSettings.self, from: Data(json.utf8))
        #expect(s.followUpMode == nil)
        let unset = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any]
        #expect(unset?["follow_up_mode"] == nil)
        s.followUpMode = "ask"
        let back = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any]
        #expect(back?["follow_up_mode"] as? String == "ask")
    }

    private func record(_ mode: String, by: String = "rule", also: Bool = false) -> FollowUpRecord {
        FollowUpRecord(clientMsgId: "m", mode: mode, decidedBy: by, reason: "r", text: "t", alsoQueued: also)
    }

    @Test func aSteeredMessageOffersTheSwitchOnlyWhileItsTurnRuns() {
        for compact in [true, false] {
            #expect(FollowUpLine.steered(record("steer"), unread: false, live: true, compact: compact)
                == FollowUpLine(text: "Steered", canSwitch: true))
            #expect(FollowUpLine.steered(record("steer", also: true), unread: false, live: true, compact: compact)
                == FollowUpLine(text: "Steered, also queued", canSwitch: false))
            #expect(!FollowUpLine.steered(record("steer"), unread: false, live: false, compact: compact).canSwitch)
            // A steer of an older daemon has no record, so nothing to switch.
            #expect(!FollowUpLine.steered(nil, unread: false, live: true, compact: compact).canSwitch)
        }
    }

    @Test func aReadSteerIsABareArrowOnIPhoneOnceTheTurnIsOver() {
        #expect(FollowUpLine.steered(record("steer"), unread: false, live: false, compact: true).text == nil)
        #expect(FollowUpLine.steered(nil, unread: false, live: true, compact: true).text == nil)
        #expect(FollowUpLine.steered(nil, unread: true, live: true, compact: true).text == "Waiting to be read")
        #expect(FollowUpLine.steered(record("steer"), unread: false, live: false, compact: false).text == "Steered")
    }

    @Test func aMessageTheDaemonQueuedKeepsItsLineOnceSent() {
        #expect(FollowUpLine.sentFromQueue(record("queue", by: "fallback"), live: true, compact: true)?.text == "Queued")
        #expect(FollowUpLine.sentFromQueue(record("queue", by: "fallback"), live: false, compact: false)?.text == "Queued")
        #expect(FollowUpLine.sentFromQueue(record("queue", by: "fallback"), live: false, compact: true) == FollowUpLine(text: nil))
        // Queued by the person, steered, or a plain message: no line.
        #expect(FollowUpLine.sentFromQueue(record("queue", by: "user"), live: true, compact: false) == nil)
        #expect(FollowUpLine.sentFromQueue(record("steer"), live: true, compact: false) == nil)
        #expect(FollowUpLine.sentFromQueue(nil, live: true, compact: false) == nil)
    }
}
