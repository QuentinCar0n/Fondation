@testable import FondationKit
import Foundation
import Testing

/// A sub-agent that asks a question is not one that needs an approval (#12): the daemon counts both
/// in `pending_approvals`.
struct ChildWaitingWordsTests {
    private func child(kind: String?, pending: Int = 1, side: Bool = false, run: String = "running") -> ThreadSummary {
        var json: [String: Any] = [
            "id": UUID().uuidString, "project_id": "p", "parent_thread_id": "parent", "title": "Pick the transport",
            "provider_instance_id": "claude", "runtime_mode": "auto", "interaction_mode": "default",
            "run_state": ["kind": run], "is_side_chat": side, "last_seq": 1, "pending_approvals": pending,
            "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1,
        ]
        json["pending_request_kind"] = kind
        return try! JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func aQuestionSaysThatItIsOne() {
        let question = child(kind: "user_input")
        #expect(ChildWaitingWords.title([question]) == "Subagent has a question")
        #expect(ChildWaitingWords.action(question) == "Open question")
        #expect(ChildWaitingWords.title([child(kind: "user_input", side: true)]) == "Side chat has a question")
        #expect(ChildWaitingWords.title([question, question]) == "2 subagents have questions")
        // An older daemon names no kind and counts nothing: the run state tells.
        let old = child(kind: nil, pending: 0, run: "awaiting_input")
        #expect(old.waitsOnAnswer && ChildWaitingWords.title([old]) == "Subagent has a question")
    }

    @Test func anApprovalKeepsItsText() {
        let approval = child(kind: "approval")
        #expect(ChildWaitingWords.title([approval]) == "Subagent needs approval")
        #expect(ChildWaitingWords.action(approval) == "Open approval")
        #expect(ChildWaitingWords.title([child(kind: nil)]) == "Subagent needs approval")
        #expect(ChildWaitingWords.title([child(kind: "approval", side: true)]) == "Side chat needs approval")
        #expect(ChildWaitingWords.title([approval, approval]) == "2 subagents need approval")
    }

    @Test func bothKindsTogetherNeedYou() {
        #expect(ChildWaitingWords.title([child(kind: "approval"), child(kind: "user_input")]) == "2 subagents need you")
        #expect(ChildWaitingWords.title([child(kind: "approval", side: true), child(kind: "user_input")]) == "2 threads need you")
        #expect(!child(kind: nil, pending: 0).waitsOnAnswer)
    }
}
