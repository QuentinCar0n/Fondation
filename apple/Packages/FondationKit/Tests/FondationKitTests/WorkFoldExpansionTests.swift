import Testing
@testable import FondationKit

@MainActor struct WorkFoldExpansionTests {
    @Test func aRunningFoldStaysOpenWhenItsFirstItemChanges() {
        let folds = WorkFoldExpansion()
        #expect(!folds.isExpanded(runId: "r1", firstItemId: "a", running: true))
        folds.set(true, runId: "r1", firstItemId: "a", running: true)
        // The fold is rebuilt while the turn streams: another first item, same run (issue #7).
        #expect(folds.isExpanded(runId: "r1", firstItemId: "b", running: true))
        // Once the run ends, the fold keeps the state it had under its own key.
        #expect(folds.isExpanded(runId: "r1", firstItemId: "a", running: false))
        #expect(!folds.isExpanded(runId: "r2", firstItemId: "a", running: true))
        folds.set(false, runId: "r1", firstItemId: "b", running: true)
        #expect(!folds.isExpanded(runId: "r1", firstItemId: "c", running: true))
    }

    @Test func aFinishedFoldDoesNotFollowTheLiveOne() {
        let folds = WorkFoldExpansion()
        folds.set(true, runId: "r1", firstItemId: "late", running: true)
        #expect(!folds.isExpanded(runId: "r1", firstItemId: "early", running: false))
    }

    @Test func theWorkingRowKeepsTheStepsOpenWhileTheyArriveAndAfterTheTurn() {
        let folds = WorkFoldExpansion()
        #expect(!folds.isActivityOpen(runId: "r1"))
        folds.setActivityOpen(true, runId: "r1")
        #expect(folds.isActivityOpen(runId: "r1"))
        #expect(!folds.isActivityOpen(runId: "r2"))
        #expect(!folds.isActivityOpen(runId: nil))
        // The turn ends: each of its folds stays open until the reader closes it.
        #expect(folds.isExpanded(runId: "r1", firstItemId: "a", running: false))
        folds.set(false, runId: "r1", firstItemId: "a", running: false)
        #expect(!folds.isExpanded(runId: "r1", firstItemId: "a", running: false))
        #expect(folds.isExpanded(runId: "r1", firstItemId: "b", running: false))
        folds.setActivityOpen(false, runId: "r1")
        #expect(!folds.isExpanded(runId: "r1", firstItemId: "b", running: false))
    }
}
