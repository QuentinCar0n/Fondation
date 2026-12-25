@testable import FondationKit
import Foundation
import Testing

/// A chat whose sub-agent waits for an answer needs the person (#12): the list said "Working" or "Done"
/// while the bell counted the request.
struct WaitingChatsTests {
    private func chat(_ id: String, under parent: String? = nil, run: String = "running", pending: Int = 0,
                      side: Bool = false) -> ThreadSummary {
        var json: [String: Any] = [
            "id": id, "project_id": "p", "title": id, "provider_instance_id": "claude", "runtime_mode": "auto",
            "interaction_mode": "default", "run_state": ["kind": run], "is_side_chat": side, "last_seq": 1,
            "pending_approvals": pending, "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1,
        ]
        json["parent_thread_id"] = parent
        if parent != nil, !side { json["link_origin"] = "delegate" }
        return try! JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func aChatNeedsYouWhenAChatUnderItWaits() {
        let threads = [chat("main"), chat("agent", under: "main", pending: 1), chat("other"), chat("busy", under: "other")]
        #expect(WaitingChats.above(threads) == ["main"])
        #expect(WaitingChats.below("main", in: threads).map(\.id) == ["agent"])
        #expect(WaitingChats.below("other", in: threads).isEmpty)
        // A side chat, by its run state alone (an older daemon counts no question).
        #expect(WaitingChats.above([chat("main", run: "completed"), chat("side", under: "main", run: "awaiting_input", side: true)]) == ["main"])
    }

    @Test func everyChatAboveTheWaitingOneNeedsYou() {
        let threads = [chat("main"), chat("side", under: "main", side: true), chat("agent", under: "side", pending: 2)]
        #expect(WaitingChats.above(threads) == ["main", "side"])
        #expect(WaitingChats.below("main", in: threads).map(\.id) == ["agent"])
        #expect(WaitingChats.below("agent", in: threads).isEmpty, "a chat is not under itself")
    }

    @Test func anAnswerEndsIt() {
        #expect(WaitingChats.above([chat("main"), chat("agent", under: "main")]).isEmpty)
        #expect(WaitingChats.above([chat("main", pending: 1)]).isEmpty, "its own request is not one of a chat under it")
    }

    @Test func aLoopOfParentsEnds() {
        let threads = [chat("a", under: "b", pending: 1), chat("b", under: "a")]
        #expect(WaitingChats.above(threads) == ["b"])
        #expect(WaitingChats.below("b", in: threads).map(\.id) == ["a"])
    }

    /// What the bell keeps open for a sub-agent, the list says on its chat, and the other way round.
    @Test func theBellAndTheListAgree() {
        for (run, pending) in [("running", 1), ("awaiting_input", 0), ("awaiting_input", 1), ("running", 0), ("completed", 0), ("failed", 0)] {
            let threads = [chat("main"), chat("agent", under: "main", run: run, pending: pending)]
            let record = NoticeRecord(key: NoticeKeys.attention("agent"), occurrence: nil, category: .approval, priority: .high, title: "",
                                      body: "", threadId: "agent", projectId: nil, firstAt: .now, lastAt: .now)
            let bell = NoticeThreadWatcher.staleAttention(open: [record], threads: threads.map { NoticeThreadState($0) }).isEmpty
            #expect(WaitingChats.above(threads).contains("main") == bell, "\(run), \(pending)")
        }
    }
}
