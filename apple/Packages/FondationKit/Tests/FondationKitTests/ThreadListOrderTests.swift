import Foundation
import Testing
@testable import FondationKit

/// The Mac sidebar and the iOS list both order rows with ThreadListOrder, from the daemon's ranks.
struct ThreadListOrderTests {
    static func thread(_ id: String, project: String = "p1", updated: Int64, pin: Int64? = nil, active: Int64? = nil) -> ThreadSummary {
        var o: [String: Any] = [
            "id": id, "project_id": project, "title": id, "provider_instance_id": "replay",
            "runtime_mode": "auto", "interaction_mode": "default", "run_state": ["kind": "idle"],
            "updated_at_ms": updated, "last_seq": 0, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0,
        ]
        if let pin { o["pin_order"] = pin }
        if let active { o["active_order"] = active }
        let data = try! JSONSerialization.data(withJSONObject: o)
        return try! JSONDecoder().decode(ThreadSummary.self, from: data)
    }

    @Test func pinnedPutsNewPinsFirstThenTheManualRank() {
        let ts = [Self.thread("a", updated: 1, pin: 1), Self.thread("b", updated: 2, pin: 0), Self.thread("c", updated: 3)]
        #expect(ThreadListOrder.pinned(ts).map(\.id) == ["c", "b", "a"])
    }

    @Test func activeKeepsTheManualRankAndSlotsNewActivityByRecency() {
        let ts = [Self.thread("old", updated: 1, active: 0), Self.thread("mid", updated: 5, active: 1),
                  Self.thread("new", updated: 9), Self.thread("between", updated: 3)]
        // "old" was dragged above "mid". An unranked thread goes before the first ranked one that
        // is less recent: "new" (9) and "between" (3) both land before "old" (1).
        #expect(ThreadListOrder.active(ts).map(\.id) == ["new", "between", "old", "mid"])
        #expect(ThreadListOrder.active([Self.thread("x", updated: 1), Self.thread("y", updated: 2)]).map(\.id) == ["y", "x"])
    }

    static func project(_ id: String, _ name: String) -> Project {
        let o: [String: Any] = [
            "id": id, "name": name, "monogram": "P", "root_path": "/tmp/\(id)", "default_runtime_mode": "auto",
            "default_provider_instance_id": "replay", "updated_at_ms": 0,
        ]
        return try! JSONDecoder().decode(Project.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    @Test func organizeSplitsStandaloneChatsFromProjectGroups() {
        let projects = [Self.project("p2", "Beta"), Self.project(Project.noProjectId, "No project"), Self.project("p1", "Alpha")]
        let ts = [
            Self.thread("loose", project: Project.noProjectId, updated: 5),
            Self.thread("orphan", project: "gone", updated: 7),
            Self.thread("a1", project: "p1", updated: 3), Self.thread("a2", project: "p1", updated: 9),
        ]
        let o = ThreadListOrder.organize(ts, projects: projects)
        // "No project" and unknown project ids are chats, newest first.
        #expect(o.chats.map(\.id) == ["orphan", "loose"])
        // Projects keep the given order, empty ones ("p2") are left out, threads use the active order.
        #expect(o.projects.map(\.id) == ["p1"])
        #expect(o.projects.first?.threads.map(\.id) == ["a2", "a1"])
        #expect(o.projects.first?.lastActivityMs == 9)
    }

    @Test func movingInsertsBeforeTheTarget() {
        #expect(ThreadListOrder.moving("c", before: "a", in: ["a", "b", "c"]) == ["c", "a", "b"])
        #expect(ThreadListOrder.moving("a", before: nil, in: ["a", "b", "c"]) == ["b", "c", "a"])
    }
}
