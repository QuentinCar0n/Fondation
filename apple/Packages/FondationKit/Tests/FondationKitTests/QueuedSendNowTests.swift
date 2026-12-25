import Foundation
import Testing
@testable import FondationKit

/// "Send now" only where it can work, and the words of the person in the queue (#11).
struct QueuedSendNowTests {
    @Test func theDaemonSaysWhyAMessageCannotGoNow() throws {
        let json = """
        {"queued":[{"run_id":"a","text":"one","attachments":[],"queued_at_ms":1,"send_now_blocked":"files"},
                   {"run_id":"b","text":"two","attachments":[],"queued_at_ms":2}],
         "can_send_now":false,"can_promote_to_steer":true}
        """
        let queue = try JSONDecoder().decode(TurnQueueDTO.self, from: Data(json.utf8))
        #expect(queue.queued.map(\.sendNowBlocked) == ["files", nil])
    }

    @MainActor @Test func theLineGivesTheReasonOnce() {
        let rule = FollowUpRecord(clientMsgId: "a", mode: "queue", decidedBy: "rule", reason: "a new topic", text: "one")
        let mine = FollowUpRecord(clientMsgId: "a", mode: "queue", decidedBy: "user", reason: "", text: "one")
        #expect(QueuedFollowUpLabel.text(record: rule, blocked: nil, otherwise: "Queued") == "Queued: a new topic")
        #expect(QueuedFollowUpLabel.text(record: rule, blocked: "files", otherwise: "Queued") == "Queued: files go with the next turn")
        // A code of a newer daemon is never shown.
        #expect(QueuedFollowUpLabel.text(record: rule, blocked: "new_code", otherwise: "Queued") == "Queued: a new topic")
        #expect(QueuedFollowUpLabel.text(record: nil, blocked: "new_code", otherwise: "Queued") == "Queued")
        for code in ["agent_cannot_steer", "other_provider", "files", "not_ready"] {
            #expect(QueuedTurnDTO.blockedText(code)?.hasPrefix("Queued: ") == true)
        }
        #expect(QueuedFollowUpLabel.text(record: mine, blocked: nil, otherwise: nil) == nil)
        #expect(QueuedFollowUpLabel.text(record: mine, blocked: nil, otherwise: "Queued") == "Queued")
    }

    @Test func theQueueShowsTheWordsAndNotTheLinks() {
        #expect(QueuedTurnDTO.shownText("  fix the test ") == "fix the test")
        #expect(QueuedTurnDTO.shownText("") == "")
        let quote = AssistantCitation(environmentId: "e", threadId: "t", messageId: "m", text: "the old way")
        #expect(QueuedTurnDTO.shownText("\(quote.serialized)\n\nuse the new one") == "use the new one")
        #expect(QueuedTurnDTO.shownText(quote.serialized) == "the old way")
    }
}
