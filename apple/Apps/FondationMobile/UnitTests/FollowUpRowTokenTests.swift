import Foundation
import Testing
@testable import FondationKit
@testable import FondationMobile

/// The row of a steered message is drawn again when its turn ends or the agent reads it (#11).
@MainActor struct FollowUpRowTokenTests {
    private func page(_ kind: String, read: Bool) throws -> TimelinePage {
        let answer = read ? ",{\"id\":\"a\",\"thread_id\":\"t\",\"run_id\":\"r1\",\"ordinal\":2,\"created_at_ms\":2,\"updated_at_ms\":2,\"kind\":{\"type\":\"reasoning\",\"text\":\"ok\"}}" : ""
        let json = """
        {"thread":{"id":"t","project_id":"p","title":"a","provider_instance_id":"claude-default","runtime_mode":"auto","interaction_mode":"default",
         "run_state":{"kind":"\(kind)","run_id":"r1"},"pinned":false,"is_side_chat":false,"queued_turns":0,"last_seq":3,"pending_approvals":0,
         "diff_added":0,"diff_removed":0,"updated_at_ms":1},
         "items":[{"id":"u","thread_id":"t","run_id":"r1","ordinal":1,"created_at_ms":1,"updated_at_ms":1,
                   "kind":{"type":"user_message","text":"also this","is_steer":true}}\(answer)],
         "has_earlier":false,"gap_before_ordinal":null,"total_items":1}
        """
        return try JSONDecoder().decode(TimelinePage.self, from: Data(json.utf8))
    }

    private func token(_ page: TimelinePage) -> MobileTimelineToken {
        .message(page.items[0], context: TimelineContext(page: page), workingRunId: TimelineDebug.workingRunId(page))
    }

    @Test func theEndOfTheTurnChangesTheRow() throws {
        let running = token(try page("running", read: true)), ended = token(try page("completed", read: true))
        #expect(running != ended)
        #expect(running.live && !ended.live)
    }

    @Test func theReadingOfTheMessageChangesTheRow() throws {
        let waiting = token(try page("running", read: false)), read = token(try page("running", read: true))
        #expect(waiting != read)
        #expect(waiting.unread && !read.unread)
    }
}
