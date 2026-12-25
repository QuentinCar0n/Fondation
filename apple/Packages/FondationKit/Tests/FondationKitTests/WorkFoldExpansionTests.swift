import Foundation
import Testing
@testable import FondationKit

@MainActor struct WorkFoldExpansionTests {
    private func steps(_ ids: String..., run: String = "r1") -> [TurnItem] {
        ids.map { id in
            let json = "{\"id\":\"\(id)\",\"thread_id\":\"t\",\"run_id\":\"\(run)\",\"ordinal\":1,\"created_at_ms\":1,\"updated_at_ms\":1,\"kind\":{\"type\":\"command_execution\",\"command\":\"ls\"}}"
            return try! JSONDecoder().decode(TurnItem.self, from: Data(json.utf8))
        }
    }

    @Test func aRunningFoldStaysOpenWhenItsFirstItemChanges() {
        let folds = WorkFoldExpansion()
        #expect(!folds.isExpanded(steps("a", "b"), running: true))
        folds.set(true, steps("a", "b"))
        // The fold is rebuilt while the turn streams: another first item, same work (issue #7).
        #expect(folds.isExpanded(steps("b", "c"), running: true))
        // Once the run ends, the fold keeps the state it had.
        #expect(folds.isExpanded(steps("a", "b", "c"), running: false))
        #expect(!folds.isExpanded(steps("a", run: "r2"), running: true))
        folds.set(false, steps("a", "b", "c"))
        #expect(!folds.isExpanded(steps("c", "d"), running: true))
    }

    @Test func aTapMovesOnlyTheFoldThatWasTapped() {
        let folds = WorkFoldExpansion()
        // An approval cut the work of the turn in two sections.
        folds.set(true, steps("late"))
        #expect(folds.isExpanded(steps("late", "later"), running: true))
        #expect(!folds.isExpanded(steps("early"), running: true))
        #expect(!folds.isExpanded(steps("early"), running: false))
        folds.set(true, steps("early"))
        folds.set(false, steps("late", "later"))
        #expect(folds.isExpanded(steps("early"), running: true))
    }

    @Test func theWorkingRowKeepsTheStepsOpenWhileTheyArriveAndAfterTheTurn() {
        let folds = WorkFoldExpansion()
        #expect(!folds.isActivityOpen(runId: "r1"))
        folds.setActivityOpen(true, runId: "r1")
        #expect(folds.isActivityOpen(runId: "r1"))
        #expect(!folds.isActivityOpen(runId: "r2"))
        #expect(!folds.isActivityOpen(runId: nil))
        // The turn ends: each of its folds stays open until the reader closes it.
        #expect(folds.isExpanded(steps("a"), running: false))
        folds.set(false, steps("a"))
        #expect(!folds.isExpanded(steps("a"), running: false))
        #expect(folds.isExpanded(steps("b"), running: false))
        folds.setActivityOpen(false, runId: "r1")
        #expect(!folds.isExpanded(steps("b"), running: false))
    }

    @Test func whatWasOpenedOrClosedDuringAnApprovalHoldsAfterIt() {
        let folds = WorkFoldExpansion()
        // The steps are closed, the agent waits for an approval, the reader opens them and allows.
        folds.set(true, steps("a"), waiting: true)
        #expect(folds.isActivityOpen(runId: "r1"))
        // The other way round.
        folds.set(false, steps("a"), waiting: true)
        #expect(!folds.isActivityOpen(runId: "r1"))
        // Opened again from the working row: the choice made during the approval does not come back.
        folds.setActivityOpen(true, runId: "r1")
        #expect(folds.isExpanded(steps("a", "b"), running: false))
        // Outside an approval, one fold of an ended turn moves alone.
        folds.set(false, steps("a"))
        #expect(folds.isActivityOpen(runId: "r1"))
    }

    @Test func onlyATurnThatNeedsAnAnswerWaits() throws {
        func state(_ kind: String) throws -> RunStateDTO {
            try JSONDecoder().decode(RunStateDTO.self, from: Data("{\"kind\":\"\(kind)\",\"run_id\":\"r1\"}".utf8))
        }
        #expect(try state("awaiting_input").waitingRunId == "r1")
        #expect(try state("running").waitingRunId == nil)
        #expect(try state("completed").waitingRunId == nil)
    }
}
