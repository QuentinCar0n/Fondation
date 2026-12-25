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

/// The pill of the iPhone and iPad, and the banner of the Mac, leave out a sub-agent whose request is on screen (#12).
@MainActor
struct ChildRequestsInlineTests {
    @Test func aRequestOutOfSightKeepsItsPill() {
        let inline = ChildRequestsInline()
        let requests = [(id: "q1", child: "a"), (id: "q2", child: "b"), (id: "q3", child: "b")]
        inline.set("parent", requests, seen: ["q1", "q2"])
        #expect(inline.isShown("a", in: "parent"))
        #expect(!inline.isShown("b", in: "parent"), "its second question is under the edge of the list")
        #expect(!inline.isShown("a", in: "other"))
        inline.set("parent", requests, seen: ["q1", "q2", "q3"])
        #expect(inline.isShown("b", in: "parent"))
        // The card is folded, or its question was answered.
        inline.set("parent", requests, seen: [])
        #expect(!inline.isShown("a", in: "parent"))
        inline.set("parent", [], seen: ["q1"])
        #expect(!inline.isShown("a", in: "parent"))
    }

    @Test func aRequestTheCardIsAboutToReadBringsNoPill() {
        let inline = ChildRequestsInline()
        #expect(!inline.isShown("a", in: "parent"), "no card reads the requests of this chat")
        inline.setRead("parent", [])
        #expect(inline.isShown("a", in: "parent"), "it has just begun to wait")
        // Read, and nothing the card can show: only its own chat takes the answer.
        inline.setRead("parent", ["a"])
        #expect(!inline.isShown("a", in: "parent"))
        inline.set("parent", ["a"])
        #expect(inline.isShown("a", in: "parent"))
        inline.set("parent", [])
        inline.setRead("parent", nil)
        #expect(!inline.isShown("a", in: "parent"))
    }

    @Test func theNewMessagesButtonIsShortBesideACard() {
        let inline = ChildRequestsInline()
        #expect(!inline.hasCard(in: "parent"))
        inline.set("parent", ["a"])
        #expect(inline.hasCard(in: "parent") && !inline.hasCard(in: "other"))
        inline.set("parent", [])
        #expect(!inline.hasCard(in: "parent"))
        #expect(NewMessagesWords.label(2, beside: true) == "2")
        #expect(NewMessagesWords.label(2, beside: false) == "2 new messages")
        #expect(NewMessagesWords.label(1, beside: false) == "1 new message")
        #expect(NewMessagesWords.spoken(1) == "1 new message" && NewMessagesWords.spoken(3) == "3 new messages")
    }
}
