@testable import FondationKit
import Foundation
import Testing

/// The side chat of the Mac had no way to stop its turn (#11).
@MainActor
struct SideChatStopTests {
    private func side(_ run: String, pending: Int = 0, kind: String? = nil) -> ThreadSummary {
        var json: [String: Any] = [
            "id": "side", "project_id": "p", "parent_thread_id": "main", "title": "Side chat", "provider_instance_id": "claude",
            "runtime_mode": "auto", "interaction_mode": "default", "run_state": ["kind": run], "is_side_chat": true,
            "last_seq": 1, "pending_approvals": pending, "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1,
        ]
        json["pending_request_kind"] = kind
        return try! JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func aTurnCanBeStopped() {
        let draft = SideChatDraft()
        #expect(draft.showsStop(side("running")) && draft.showsStop(side("starting")))
        #expect(draft.showsStop(side("awaiting_input", pending: 1, kind: "approval")), "an approval keeps the turn open, as in the main chat")
        #expect(!draft.showsStop(side("completed")) && !draft.showsStop(side("idle")))
        #expect(!draft.showsStop(side("awaiting_input", pending: 1, kind: "user_input")), "a question is answered, not stopped")
    }

    @Test func aMessageToSendKeepsItsButton() {
        let draft = SideChatDraft()
        draft.text = "Also check the tests"
        #expect(!draft.showsStop(side("running")))
        draft.text = " \n"
        #expect(draft.showsStop(side("running")))
    }
}
