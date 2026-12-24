import Foundation
import Testing
@testable import FondationKit

/// When the queue of the side chat is read again (#11).
struct SideChatQueueTests {
    private func thread(_ id: String = "side", _ kind: String = "running", queued: Int) throws -> ThreadSummary {
        let json = """
        {"id":"\(id)","project_id":"p","parent_thread_id":"main","title":"s","branch":null,"worktree_path":null,
         "provider_instance_id":"claude-default","model_id":null,"runtime_mode":"auto","interaction_mode":"default",
         "run_state":{"kind":"\(kind)","run_id":"r1"},"settled_at_ms":null,"snoozed_until_ms":null,"pinned":false,"group_name":null,
         "is_side_chat":true,"queued_turns":\(queued),"last_seq":3,"pending_approvals":0,"diff_added":0,"diff_removed":0,"updated_at_ms":1}
        """
        return try JSONDecoder().decode(ThreadSummary.self, from: Data(json.utf8))
    }

    @Test func itIsReadAgainWhenAMessageEntersOrLeavesOrTheTurnEnds() throws {
        let one = SideChatQueue.Key(try thread(queued: 1))
        #expect(one == SideChatQueue.Key(try thread(queued: 1)))
        #expect(one != SideChatQueue.Key(try thread(queued: 2)))
        #expect(one != SideChatQueue.Key(try thread("side", "completed", queued: 1)))
        #expect(one != SideChatQueue.Key(try thread("other", queued: 1)))
        #expect(SideChatQueue.Key(nil).queued == 0)
    }
}
