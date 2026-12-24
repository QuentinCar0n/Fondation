import FondationKit
import XCTest
@testable import FondationMobile

/// The chat of a sub-agent that waits for an answer, in the lists of the iPhone and iPad (#12).
@MainActor
final class NeedsYouRowTests: XCTestCase {
    private func chat(_ id: String, under parent: String? = nil, run: String = "running", pending: Int = 0) -> [String: Any] {
        var json: [String: Any] = [
            "id": id, "project_id": "p", "title": id, "provider_instance_id": "claude", "runtime_mode": "auto",
            "interaction_mode": "default", "run_state": ["kind": run], "is_side_chat": false, "last_seq": 1,
            "pending_approvals": pending, "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1,
        ]
        if let parent { json["parent_thread_id"] = parent; json["link_origin"] = "delegate" }
        return json
    }

    private func threads(_ json: [[String: Any]]) throws -> [ThreadSummary] {
        try JSONDecoder().decode([ThreadSummary].self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testAWorkingChatWithAWaitingSubagentNeedsYou() throws {
        let t = try threads([chat("main"), chat("agent", under: "main", pending: 1)])
        let status = MobileListStatus.of(t[0], unread: false, childWaits: WaitingChats.above(t).contains("main"))
        XCTAssertEqual(status?.label, "Needs you")
        XCTAssertEqual(MobileListStatus.of(t[0], unread: false)?.label, "Working")
    }

    func testAFinishedChatWithAWaitingSubagentNeedsYou() throws {
        let t = try threads([chat("main", run: "completed"), chat("agent", under: "main", pending: 1)])
        XCTAssertEqual(MobileListStatus.of(t[0], unread: true, childWaits: WaitingChats.above(t).contains("main"))?.label, "Needs you")
    }

    /// The line of the home screen opens the chat, where the card of the request is, not the sub-agent.
    func testTheHomeLineOpensTheChatOfTheSubagent() throws {
        let t = try threads([chat("main"), chat("agent", under: "main", pending: 1)])
        XCTAssertEqual(MobileHomeContinueCard.pick(t), .init(thread: t[0], needsYou: true))
    }

    /// The list itself: the row, and its place out of the Working section.
    func testTheRowLeavesTheWorkingSection() throws {
        let shell: [String: Any] = [
            "environment": ["environment_id": "env_test", "name": "Mac", "hostname": "Mac", "os": "macos", "arch": "aarch64",
                            "always_on": false, "protocol_version": 2, "daemon_version": "0.1.0", "idle_rss_kb": 1, "routes": [String]()],
            "projects": [[String: Any]](), "settled_count": 0, "cursor_seq": 1,
            "active_threads": [chat("main"), chat("agent", under: "main", pending: 1), chat("busy")],
        ]
        let snapshot = try JSONDecoder().decode(ShellSnapshot.self, from: JSONSerialization.data(withJSONObject: shell))
        let model = MobileChatsListModel(shell: snapshot, settled: [], pullRequests: [], scope: "all", query: "")
        XCTAssertEqual(model.active.map(\.id), ["main"])
        XCTAssertEqual(model.active.first?.status?.label, "Needs you")
        XCTAssertEqual(model.working.map(\.id), ["busy"])
        XCTAssertEqual(MobileThreadAFolders.dot(model.active)?.label, "needs you")
    }
}
