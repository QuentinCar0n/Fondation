import FondationWidgetCore
import Foundation
import Testing
@testable import FondationKit

/// #2: what the lists, the notices, the main chat and the bot page show of a request for a saved secret.
@MainActor
struct SecretRequestSurfacesTests {
    private func state(_ kind: String, run: String? = "r1", pending: UInt32 = 0, seq: UInt64 = 0) -> NoticeThreadState {
        NoticeThreadState(id: "t1", title: "Ship", kind: kind, runId: run, pendingApprovals: pending,
                          pendingRequestKind: pending > 0 ? "approval" : nil, lastSeq: seq)
    }

    @Test func theSecondRequestOfATurnIsAnotherNotice() {
        var w = NoticeThreadWatcher()
        _ = w.update([state("running")])
        let one = w.update([state("awaiting_input", pending: 1, seq: 4)])
        #expect(w.update([state("running", seq: 5)]).resolved.contains(NoticeKeys.attention("t1")))
        let two = w.update([state("awaiting_input", pending: 1, seq: 8)])
        #expect(one.drafts.map(\.category) == [.approval] && two.drafts.map(\.category) == [.approval])
        #expect(one.drafts[0].occurrence != two.drafts[0].occurrence)
        #expect(w.update([state("awaiting_input", pending: 1, seq: 9)]).drafts.isEmpty, "the same request")
    }

    @Test func aRequestOutsideATurnIsANoticeUntilItCloses() {
        var w = NoticeThreadWatcher()
        _ = w.update([state("idle", run: nil)])
        #expect(w.update([state("idle", run: nil, pending: 1, seq: 4)]).drafts.map(\.key) == [NoticeKeys.attention("t1")])
        // A turn starts and ends while the card stays open: it still asks.
        #expect(!w.update([state("running", pending: 1, seq: 5)]).resolved.contains(NoticeKeys.attention("t1")))
        #expect(!w.update([state("idle", run: nil, pending: 1, seq: 9)]).resolved.contains(NoticeKeys.attention("t1")))
        let closed = w.update([state("idle", run: nil, seq: 10)])
        #expect(closed.resolved == [NoticeKeys.attention("t1")] && closed.drafts.isEmpty)
    }

    @Test func theFieldOffersToRedirectOnlyATurnThatWaits() {
        let outside = ThreadStatusLineTests.thread(run: ["kind": "idle"], pending: 1, requestKind: "approval")
        #expect(ThreadStatusLine.composerPlaceholder(outside) == nil)
    }

    @Test func aQuestionOutsideATurnHasNoStop() {
        let outside = ThreadStatusLineTests.thread(run: ["kind": "idle"], pending: 1, requestKind: "user_input")
        let inTurn = ThreadStatusLineTests.thread(run: ["kind": "awaiting_input", "run_id": "r1"], pending: 1, requestKind: "user_input")
        #expect(!outside.questionHasTurn && inTurn.questionHasTurn)
    }

    @Test func aPickedItemShowsItsNameNotItsNumber() {
        let options = [UserInputOptionDTO(label: "GitHub (home)", value: "0"), UserInputOptionDTO(label: "GitHub (work)", value: "1")]
        #expect(UserInputAnswerDTO.choices(["1"]).display(options) == "GitHub (work)")
        #expect(UserInputAnswerDTO.text("1").display(options) == "GitHub (work)")
        #expect(UserInputAnswerDTO.choices([]).display(options) == "None selected")
        #expect(UserInputAnswerDTO.text("other words").display(options) == "other words")
    }

    @Test func theMainChatWaitsForTheRealCard() throws {
        func update(_ kind: String, _ id: String) throws -> ChatUpdateDTO {
            try JSONDecoder().decode(ChatUpdateDTO.self, from: Data("""
            {"key":"k","event":"needs_decision","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5,"refs":[],
             "decision":{"kind":"\(kind)","request_id":"\(id)","question":"OnePass: Fondation would like to use \\"GitHub\\" for github.com","command":"Values: username, password","options":["GitHub"]}}
            """.utf8))
        }
        #expect(try update("user_input", "secapr_which").requestItem(fetched: nil) == nil)
        #expect(try update("approval", "secapr_page").requestItem(fetched: nil) == nil)
        #expect(try update("user_input", "q1").requestItem(fetched: nil) != nil)
        #expect(MainChatWords.ask(try #require(update("approval", "secapr_page").decision)) == #""GitHub" for github.com"#)
        #expect(MainChatWords.ask(try #require(update("approval", "apr_1").decision)) == "Values: username, password")
    }

    @Test func aYesToALockedManagerAllowsNothing() {
        func words(_ id: String, _ choice: ApprovalScope) -> String {
            ApprovalResultText.confirmed(PendingApprovalAnswer(threadId: "t", requestId: id, choice: choice, isBot: false, notificationId: "n",
                                                               noticeKey: nil, summary: "1Password is locked", machine: "Mac")).title
        }
        #expect(words("secapr_unlock_1", .once) == "Unlock requested · 1Password is locked")
        #expect(words("secapr_unlock_1", .decline) == "Declined · 1Password is locked")
        #expect(words("secapr_page", .once) == "Allowed · 1Password is locked")
    }
}
