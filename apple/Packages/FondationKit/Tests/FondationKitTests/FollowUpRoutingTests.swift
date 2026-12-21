import Foundation
import Testing
@testable import FondationKit

/// Queue or Steer decided by the daemon (#11): the decision the daemon answers, the label lookup
/// and the one-time import of an app's old local choice.
@MainActor
struct FollowUpRoutingTests {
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
}
