import Foundation
import Testing
@testable import FondationWidgetCore

@Suite struct ApprovalNotificationTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func answer(_ rid: String = "req_1", choice: ApprovalScope = .once, at: Date? = nil) -> PendingApprovalAnswer {
        PendingApprovalAnswer(threadId: "thr_1", requestId: rid, choice: choice, isBot: false, notificationId: "n1",
                              noticeKey: "attention:thr_1", summary: "git push", machine: "MacBook Pro", now: at ?? now)
    }

    @Test func wordsFollowTheSharedVerbs() {
        #expect(ApprovalResultText.confirmed(answer()).title == "Allowed · git push")
        #expect(ApprovalResultText.queued(answer()).body == "Answer will be sent when MacBook Pro is back.")
    }

    @Test func dispatchOutcome() {
        #expect(ApprovalSendOutcome.dispatch(status: nil) == .retry)
        #expect(ApprovalSendOutcome.dispatch(status: 204) == .confirmed)
        #expect(ApprovalSendOutcome.dispatch(status: 503) == .retry)
        #expect(ApprovalSendOutcome.dispatch(status: 429) == .retry)
        #expect(ApprovalSendOutcome.dispatch(status: 409) == .refused)
    }

    @Test func closedRequestKeepsOurOwnAnswer() {
        // A dispatch that landed but whose response was lost is a success, not "already answered".
        #expect(ApprovalSendOutcome.closed(decisionApproves: true, choice: .once) == .confirmed)
        #expect(ApprovalSendOutcome.closed(decisionApproves: false, choice: .once) == .alreadyAnswered)
        #expect(ApprovalSendOutcome.closed(decisionApproves: nil, choice: .decline) == .alreadyAnswered)
    }

    @Test func queueKeepsOneAnswerPerRequestAndBacksOff() {
        var q = ApprovalAnswerQueue()
        q.add(answer(choice: .once))
        let second = answer(choice: .decline)
        q.add(second)
        #expect(q.items.count == 1)
        #expect(q.items.first?.choice == .decline)
        q.markFailed(second.id, now: now)
        #expect(q.due(now).isEmpty)
        #expect(q.due(now.addingTimeInterval(2)).count == 1)
        q.markFailed(second.id, now: now)
        #expect(q[second.id]?.nextAttemptAt == now.addingTimeInterval(5))
        q.makeAllDue(now)
        #expect(q.due(now).count == 1)
        #expect(ApprovalAnswerQueue.backoff(9) == 60)
    }

    @Test func queueSurvivesCodingAndExpires() throws {
        var q = ApprovalAnswerQueue()
        q.add(answer("old", at: now.addingTimeInterval(-13 * 3600)))
        q.add(answer("new"))
        let back = try JSONDecoder().decode(ApprovalAnswerQueue.self, from: JSONEncoder().encode(q))
        #expect(back == q)
        var e = back
        #expect(e.dropExpired(now).map(\.requestId) == ["old"])
        #expect(e.items.map(\.requestId) == ["new"])
    }

    @Test func payloadParsing() {
        let info: [AnyHashable: Any] = [ApprovalNotificationPayload.commandKey: " git push ",
                                        ApprovalNotificationPayload.previewTargetKey: "0.1,0.2,0.3,0.4",
                                        ApprovalNotificationPayload.sourceKey: ""]
        let c = ApprovalNotificationPayload.parse(info)
        #expect(c.command == "git push")
        #expect(c.source == nil)
        #expect(c.previewTarget == [0.1, 0.2, 0.3, 0.4])
        #expect(ApprovalNotificationPayload.decodeTarget("1,2") == nil)
        #expect(ApprovalNotificationPayload.encodeTarget([0.5, 0.5, 0.1, 0.1]).flatMap(ApprovalNotificationPayload.decodeTarget) == [0.5, 0.5, 0.1, 0.1])
    }

    @Test func contextAndSummary() {
        #expect(ApprovalNotificationPayload.contextLine(source: "notes-app", machine: "MacBook Pro", date: now, now: now) == "notes-app · MacBook Pro · now")
        #expect(ApprovalNotificationPayload.contextLine(source: nil, machine: nil, date: now, now: now) == "now")
        #expect(ApprovalNotificationPayload.summary(command: "git push\nmore", fallback: "x") == "git push")
        #expect(ApprovalNotificationPayload.summary(command: nil, fallback: "Run tests") == "Run tests")
        #expect(ApprovalNotificationPayload.summary(command: String(repeating: "a", count: 60), fallback: nil).count == 48)
    }
}
