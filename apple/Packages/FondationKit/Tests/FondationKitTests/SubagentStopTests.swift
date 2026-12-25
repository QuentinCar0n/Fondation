import Foundation
import Testing
@testable import FondationKit

/// Stop on every agent that has not ended, and the agents that show (#12).
struct SubagentStopTests {
    private func thread(_ id: String, parent: String?, origin: String?, pinned: Bool = false) throws -> ThreadSummary {
        func q(_ s: String?) -> String { s.map { "\"\($0)\"" } ?? "null" }
        let json = """
        {"id":"\(id)","project_id":"p","parent_thread_id":\(q(parent)),"link_origin":\(q(origin)),"title":"a","branch":null,"worktree_path":null,
         "provider_instance_id":"claude-default","model_id":null,"runtime_mode":"auto","interaction_mode":"default",
         "run_state":{"kind":"idle"},"settled_at_ms":null,"snoozed_until_ms":null,"pinned":\(pinned),"group_name":null,
         "is_side_chat":false,"queued_turns":0,"last_seq":3,"pending_approvals":0,"diff_added":0,"diff_removed":0,"updated_at_ms":1}
        """
        return try JSONDecoder().decode(ThreadSummary.self, from: Data(json.utf8))
    }

    private func card(_ status: String) throws -> SubagentCard {
        let json = """
        {"id":"i","thread_id":"main","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,
         "kind":{"type":"subagent","role":"A","status":"\(status)","child_thread_id":"c","started_at_ms":1}}
        """
        return SubagentCard(try JSONDecoder().decode(TurnItem.self, from: Data(json.utf8)), child: nil)
    }

    @Test func anAgentThatWaitsCanBeStopped() throws {
        for status in ["running", "awaiting_input", "waiting_to_start", "waiting_for_slot", "paused"] {
            #expect(try card(status).canStop, "\(status)")
        }
        for status in ["completed", "failed", "cancelled", "promoted"] {
            #expect(try !card(status).canStop, "\(status)")
        }
    }

    @Test func everyAgentAtWorkShowsAndOnlyFinishedOnesFold() {
        let four = SubagentGroup.shown([.working, .working, .queued, .paused], all: false)
        #expect(four.indices == [0, 1, 2, 3])
        #expect(four.more == 0)
        let mixed = SubagentGroup.shown([.completed, .completed, .stopped, .failed, .waiting], all: false)
        #expect(mixed.indices == [0, 1, 3, 4])
        #expect(mixed.more == 1)
        let all = SubagentGroup.shown([.completed, .completed, .stopped], all: true)
        #expect(all.indices == [0, 1, 2])
        #expect(all.more == 1)
    }

    @Test func aSubagentShowsInItsChatAndNotInTheList() throws {
        let main = try thread("main", parent: nil, origin: nil)
        let agent = try thread("a", parent: "main", origin: "delegate")
        let promoted = try thread("b", parent: "main", origin: nil)
        let fork = try thread("c", parent: "main", origin: "fork")
        let pinned = try thread("d", parent: "main", origin: "delegate", pinned: true)
        let orphan = try thread("e", parent: "gone", origin: "delegate")
        let all = [main, agent, promoted, fork, pinned, orphan]
        #expect(all.filter { !$0.isListedInItsChat(among: all) }.map(\.id) == ["main", "b", "c", "d", "e"])
    }
}
