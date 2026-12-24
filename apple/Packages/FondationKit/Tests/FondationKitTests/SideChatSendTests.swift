@testable import FondationKit
import Foundation
import Testing

/// Texts that used to skip the outbox and were lost when the host did not take them (#16).
extension ChatReliabilityClientTests {
    private func keys() -> [String] {
        ChatReliabilityStub.sent().filter { $0.path == "/api/dispatch" }.compactMap {
            (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["idempotency_key"] as? String
        }
    }

    /// The new side chat was made, its message was not taken: the caller gets it back with the reason, and the
    /// same words sent again keep their ids.
    @Test func aSideChatMessageTheHostDidNotTakeComesBackAndRunsOnce() async {
        let s = store()
        s.selectedThreadId = "t1"
        nonisolated(unsafe) var fails = true
        ChatReliabilityStub.reset { r in
            guard r.path == "/api/dispatch" else { return (404, Data()) }
            let isSend = String(decoding: r.body, as: UTF8.self).contains("send_turn")
            return isSend && fails ? (429, Data("too many".utf8)) : (200, Data("{}".utf8))
        }
        let words = SideChatMessage(text: "why?", files: [], parent: "t1", project: "p1", provider: "replay")
        let back = await s.sendSideChat(words)
        #expect(back?.failure != nil)
        #expect(s.sendTurnFailure == nil, "the main chat does not say it for the side chat")
        fails = false
        let again = SideChatMessage(text: "why?", files: [], parent: "t1", project: "p1", provider: "replay")
        #expect(await s.sendSideChat(again, last: back) == nil)
        let sent = Self.dispatched()
        #expect(sent.map { $0["type"] as? String } == ["create_thread", "send_turn", "send_turn"])
        #expect(sent[0]["is_side_chat"] as? Bool == true && sent[0]["parent_thread_id"] as? String == "t1")
        #expect(sent[1]["run_id"] as? String == sent[2]["run_id"] as? String)
        #expect(keys()[1] == keys()[2])
    }

    @Test func aSideChatTheHostRefusesToMakeGivesTheReason() async {
        let s = store()
        ChatReliabilityStub.reset { _ in (400, Data("no such project".utf8)) }
        let back = await s.sendSideChat(SideChatMessage(text: "why?", files: [], parent: "t1", project: "p1", provider: "replay"))
        #expect(back?.failure?.contains("no such project") == true)
        #expect(s.sideChatThreadId == nil)
    }

    /// What to do instead of what waits for an approval goes out as a refusal with this text, once.
    @Test func theAnswerToAnApprovalTravelsInTheOutbox() async {
        let s = store()
        var m = OutboxMessage(threadId: "t1", text: "use the other file")
        m.route = .decline
        ChatReliabilityStub.reset { _ in (429, Data()) }
        #expect(await s.outboxSend(m).status == 429)
        ChatReliabilityStub.reset { _ in (200, Data("{}".utf8)) }
        #expect(await s.outboxSend(m).status == 200)
        let c = Self.dispatched()
        #expect(c.count == 1 && c[0]["type"] as? String == "steer_run")
        #expect(c[0]["decline_pending_request"] as? Bool == true)
        #expect(c[0]["steer_id"] as? String == "str_\(m.runId!)")
        #expect(keys() == [m.idempotencyKey!])
    }
}
