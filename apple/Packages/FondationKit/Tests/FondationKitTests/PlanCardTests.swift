import Foundation
import Testing
@testable import FondationKit

/// Where a plan sits in the chat, and what its card says (PlanCard.swift).
struct PlanCardTests {
    static func item(_ type: String, id: String, run: String, at ms: Int64, updated: Int64? = nil,
                     steps: [String]? = nil) -> TurnItem {
        var kind: [String: Any] = ["type": type]
        if let steps { kind["items"] = steps.enumerated().map { ["title": "S\($0.offset + 1)", "status": $0.element] } }
        let o: [String: Any] = ["id": id, "thread_id": "t1", "run_id": run, "ordinal": ms,
                                "created_at_ms": ms, "updated_at_ms": updated ?? ms, "kind": kind]
        return try! JSONDecoder().decode(TurnItem.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    static func message(_ id: String, run: String, at ms: Int64) -> TurnItem { item("user_message", id: id, run: run, at: ms) }

    /// A first turn that left its plan open, then a second message.
    static func secondTurn(steps: [String] = ["completed", "in_progress", "pending"]) -> [TurnItem] {
        [message("u1", run: "r1", at: 1), item("todo_list", id: "p1", run: "r1", at: 2, steps: steps),
         item("assistant_message", id: "a1", run: "r1", at: 3), message("u2", run: "r2", at: 10),
         item("command_execution", id: "c2", run: "r2", at: 11)]
    }

    @Test func anOpenPlanFollowsTheNextMessageWhileTheAgentWorks() throws {
        let out = TimelinePlanRows.arranged(Self.secondTurn(), workingRunId: "r2")
        #expect(out.map(\.id) == ["u1", "a1", "u2", "c2", "plan_carried_p1"])
        let plan = try #require(out.last)
        // It joins the running turn: its run, and dates that make no day divider or order jump.
        #expect(plan.runId == "r2")
        #expect(plan.createdAtMs == 10)
        #expect(plan.ordinal == 11)
        #expect(TimelinePlanRows.place(plan, workingRunId: "r2") == .carried)
        #expect(TimelinePlanRows.sourceId(plan) == "p1")
    }

    @Test func thePlanGoesBackWhenTheTurnEnds() {
        let items = Self.secondTurn()
        #expect(TimelinePlanRows.arranged(items, workingRunId: nil) == items)
        #expect(TimelinePlanRows.place(items[1], workingRunId: nil) == .still)
    }

    @Test func aFinishedPlanStaysWhereItIs() {
        let items = Self.secondTurn(steps: ["completed", "done"])
        #expect(TimelinePlanRows.arranged(items, workingRunId: "r2") == items)
    }

    @Test func aNewPlanReplacesTheCarriedOne() {
        let items = Self.secondTurn() + [Self.item("todo_list", id: "p2", run: "r2", at: 12, steps: ["in_progress"])]
        #expect(TimelinePlanRows.arranged(items, workingRunId: "r2") == items)
        #expect(TimelinePlanRows.place(items[5], workingRunId: "r2") == .live)
    }

    @Test func aPlanTheAgentLeftForAWholeTurnIsNotCarriedAgain() {
        let items = Self.secondTurn() + [Self.message("u3", run: "r3", at: 20)]
        #expect(TimelinePlanRows.arranged(items, workingRunId: "r3") == items)
    }

    @Test func aMessageSentDuringTheTurnKeepsThePlanBelowIt() throws {
        // Steered message: same run. Not touched since: carried. Updated since: live again.
        func items(updated: Int64) -> [TurnItem] {
            [Self.message("u1", run: "r1", at: 1),
             Self.item("todo_list", id: "p1", run: "r1", at: 2, updated: updated, steps: ["in_progress", "pending"]),
             Self.message("steer", run: "r1", at: 10)]
        }
        let before = try #require(TimelinePlanRows.arranged(items(updated: 5), workingRunId: "r1").last)
        #expect(TimelinePlanRows.place(before, workingRunId: "r1") == .carried)
        let after = try #require(TimelinePlanRows.arranged(items(updated: 15), workingRunId: "r1").last)
        #expect(after.id == "plan_moved_p1")
        #expect(TimelinePlanRows.place(after, workingRunId: "r1") == .live)
        #expect(TimelinePlanRows.sourceId(after) == "p1")
    }

    @Test func anEmptiedPlanHasNoRow() {
        let items = [Self.message("u1", run: "r1", at: 1), Self.item("todo_list", id: "p1", run: "r1", at: 2, steps: [])]
        #expect(TimelinePlanRows.arranged(items, workingRunId: "r1").map(\.id) == ["u1"])
    }

    @Test func theSummaryNamesTheCurrentStep() {
        func summary(_ states: [String]) -> FPlanSummary {
            FPlanSummary(FChecklist.steps(states.enumerated().map { TodoEntryDTO(title: "S\($0.offset + 1)", status: $0.element) }))
        }
        let open = summary(["completed", "in_progress", "pending"])
        #expect(open.count == "1 of 3")
        #expect(open.current == 2)
        #expect(open.currentTitle == "S2")
        // Nothing marked as running: the next one to do.
        #expect(summary(["completed", "pending", "pending"]).current == 2)
        let done = summary(["completed", "done"])
        #expect(done.count == "All done")
        #expect(done.current == nil)
        #expect(done.currentTitle == nil)
    }

    @Test @MainActor func theFoldIsKeptPerPlanWhereverItsRowIs() {
        let folds = PlanFolds()
        #expect(folds.isOpen("p1", byDefault: true))
        folds.set(false, "p1")
        #expect(!folds.isOpen("p1", byDefault: true))
        #expect(folds.isOpen("p2", byDefault: true))
        #expect(!folds.isOpen("p2", byDefault: false))
    }
}
