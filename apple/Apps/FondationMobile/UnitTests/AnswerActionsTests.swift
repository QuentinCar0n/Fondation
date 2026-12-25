import Foundation
import Testing
@testable import FondationKit
@testable import FondationMobile

/// Which answer of a chat has its bar of actions on iPhone, at each step of a second turn (#23).
@MainActor struct AnswerActionsTests {
    private typealias Row = (id: String, run: String, type: String, text: String)
    private let first: [Row] = [("u1", "r1", "user_message", "Write"), ("a1", "r1", "assistant_message", "Done.")]
    private let ask: Row = ("u2", "r2", "user_message", "Again")
    private let step: Row = ("s2", "r2", "command_execution", "")
    private let answer: Row = ("a2", "r2", "assistant_message", "Step 1")

    private func latest(_ rows: [Row], running: String? = nil, streaming: String? = nil, lastRow: String? = nil) throws -> String {
        let items = rows.enumerated().map { i, r in
            ["id": r.id, "thread_id": "t", "run_id": r.run, "ordinal": i + 1, "created_at_ms": 1, "updated_at_ms": 1,
             "kind": r.type == "command_execution" ? ["type": r.type, "command": "ls"]
                 : ["type": r.type, "text": r.text, "streaming": r.id == streaming]] as [String: Any]
        }
        let state = running.map { ["kind": "running", "run_id": $0] } ?? ["kind": "idle"]
        let thread: [String: Any] = [
            "id": "t", "project_id": "p", "title": "a", "provider_instance_id": "claude", "runtime_mode": "auto",
            "interaction_mode": "default", "run_state": state, "is_side_chat": false, "last_seq": 1,
            "pending_approvals": 0, "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1]
        let page: [String: Any] = ["thread": thread, "items": items, "has_earlier": false, "total_items": items.count]
        let shown = try JSONDecoder().decode(TimelinePage.self, from: JSONSerialization.data(withJSONObject: page))
        return MobileTimelineLatest.assistantId(shown, last: shown.items.first { $0.id == lastRow })
    }

    @Test func theBarLeavesWithTheNextMessageAndNotLater() throws {
        #expect(try latest(first) == "a1")
        #expect(try latest(first + [ask], running: "r2") == MobileTimelineLatest.none)
        #expect(try latest(first + [ask, step], running: "r2") == MobileTimelineLatest.none)
    }

    @Test func theEndOfATurnChangesNoBar() throws {
        let whole = first + [ask, step, answer]
        #expect(try latest(whole, running: "r2", streaming: "a2") == "a2")
        #expect(try latest(whole, running: "r2") == "a2")
        #expect(try latest(whole) == "a2")
    }

    @Test func aStepAfterTheAnswerTakesTheBarOnlyWhileTheTurnRuns() throws {
        let rows = first + [ask, answer, step]
        #expect(try latest(rows, running: "r2") == MobileTimelineLatest.none)
        #expect(try latest(rows) == "a2")
    }

    /// The step has no row while the steps are hidden: the answer keeps the place of its bar, for the live line.
    @Test func aStepThatIsNotShownLeavesThePlaceOfTheBar() throws {
        let rows = first + [ask, answer, step]
        #expect(try latest(rows, running: "r2", lastRow: "a2") == "a2")
        #expect(try latest(first + [step], running: "r2", lastRow: "a1") == MobileTimelineLatest.none, "the answer of the turn before")
    }

    @Test func aQuietCheckOfABotLeavesTheBarWhereItIs() throws {
        let invite: Row = ("u3", "r3", "user_message", "[Fondation heartbeat · 12:00]")
        #expect(try latest(first + [invite], running: "r3") == "a1")
        #expect(try latest(first + [invite, ("a3", "r3", "assistant_message", "NOTHING")]) == "a1")
        #expect(try latest(first + [invite, ("a3", "r3", "assistant_message", "Mail to answer.")]) == "a3")
    }
}
