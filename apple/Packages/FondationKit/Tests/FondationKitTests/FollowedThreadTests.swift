import Foundation
import Testing
@testable import FondationKit

/// The panel of a sub-agent follows it (#7, #12).
@MainActor struct FollowedThreadTests {
    private func page(_ id: String, _ kind: String, items: Int, run: String = "r1") throws -> TimelinePage {
        let rows = (0..<items).map { i in
            "{\"id\":\"itm\(i)\",\"thread_id\":\"\(id)\",\"run_id\":\"\(run)\",\"ordinal\":\(i + 1),\"created_at_ms\":1,\"updated_at_ms\":1,\"kind\":{\"type\":\"reasoning\",\"text\":\"t\(i)\"}}"
        }.joined(separator: ",")
        let json = """
        {"thread":\(Self.thread(id, kind, run: run)),"items":[\(rows)],"has_earlier":false,"gap_before_ordinal":null,"total_items":\(items)}
        """
        return try JSONDecoder().decode(TimelinePage.self, from: Data(json.utf8))
    }

    private static func thread(_ id: String, _ kind: String, run: String, waits: Int = 0) -> String {
        """
        {"id":"\(id)","project_id":"p","parent_thread_id":"main","link_origin":"delegate","title":"[A] a","branch":null,"worktree_path":null,
         "provider_instance_id":"claude-default","model_id":null,"runtime_mode":"auto","interaction_mode":"default",
         "run_state":{"kind":"\(kind)","run_id":"\(run)"},"settled_at_ms":null,"snoozed_until_ms":null,"pinned":false,"group_name":"subagents",
         "is_side_chat":false,"queued_turns":0,"last_seq":3,"pending_approvals":\(waits),"diff_added":0,"diff_removed":0,"updated_at_ms":1}
        """
    }

    @Test func itReadsAgainWhileTheAgentWorksAndStopsAtItsEnd() async throws {
        var pages = [try page("a", "running", items: 1), try page("a", "running", items: 2), try page("a", "completed", items: 3)]
        var reads = 0
        let followed = FollowedThread()
        await followed.follow("a", every: .milliseconds(1)) { reads += 1; return pages.removeFirst() }
        #expect(reads == 3)
        #expect(followed.page?.items.count == 3)
    }

    @Test func aCutOfTheConnectionKeepsThePageAndReadsAgain() async throws {
        var pages: [TimelinePage?] = [try page("a", "running", items: 1), nil, try page("a", "completed", items: 2)]
        let followed = FollowedThread()
        await followed.follow("a", every: .milliseconds(1)) { pages.removeFirst() }
        #expect(followed.page?.items.count == 2)
        #expect(!followed.failed)
    }

    @Test func openingTheSameAgentAgainKeepsItsPageOnScreen() async throws {
        let done = try page("a", "completed", items: 2)
        let followed = FollowedThread()
        await followed.follow("a", every: .milliseconds(1)) { done }
        var duringRead: Int?
        await followed.follow("a", every: .milliseconds(1)) { duringRead = followed.page?.items.count; return done }
        #expect(duringRead == 2)
        var ofAnother: Int?
        let other = try page("b", "completed", items: 1)
        await followed.follow("b", every: .milliseconds(1)) { ofAnother = followed.page?.items.count; return other }
        #expect(ofAnother == nil)
        #expect(followed.page?.thread.id == "b")
    }

    @Test func aFirstReadThatFailsSaysSo() async {
        let followed = FollowedThread()
        await followed.follow("a", every: .milliseconds(1)) { nil }
        #expect(followed.failed)
        #expect(followed.page == nil)
    }

    @Test func aNewStateOfTheAgentReadsItsPageAgain() throws {
        func key(_ kind: String, waits: Int = 0) throws -> FollowedThread.Key {
            .init(threadId: "a", summary: try JSONDecoder().decode(ThreadSummary.self, from: Data(Self.thread("a", kind, run: "r1", waits: waits).utf8)))
        }
        #expect(try key("running") == key("running"))
        #expect(try key("running") != key("completed"))
        #expect(try key("running") != key("running", waits: 1))
    }

    @Test func everyAgentThatHasNotEndedCanBeStopped() {
        for state in [AgentRunState.working, .waiting, .queued, .waitingForSlot, .paused] { #expect(state.canStop) }
        for state in [AgentRunState.completed, .failed, .stopped, .idle] { #expect(!state.canStop) }
    }
}
