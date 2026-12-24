import Foundation
import Testing
@testable import FondationKit

/// Mappings behind the calm timeline pieces (FondationTimelineStyle.swift).
struct FondationTimelineStyleTests {
    static func item(_ kind: [String: Any], id: String = "i", run: String = "r1") -> TurnItem {
        let o: [String: Any] = ["id": id, "thread_id": "t1", "run_id": run, "ordinal": 1,
                                "created_at_ms": 0, "updated_at_ms": 0, "kind": kind]
        return try! JSONDecoder().decode(TurnItem.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    @Test func todoStatusMapsToStepState() {
        #expect(FStepState(todoStatus: "in_progress") == .active)
        #expect(FStepState(todoStatus: "inProgress") == .active)
        #expect(FStepState(todoStatus: "completed") == .done)
        #expect(FStepState(todoStatus: "done") == .done)
        #expect(FStepState(todoStatus: "pending") == .pending)
        #expect(FStepState(todoStatus: "") == .pending)
    }

    @Test func checklistKeepsOrderAndRepeatedTitles() {
        let steps = FChecklist.steps([TodoEntryDTO(title: "A", status: "completed"),
                                      TodoEntryDTO(title: "A", status: "in_progress"),
                                      TodoEntryDTO(title: "B", status: "pending")])
        #expect(steps.map(\.id) == [0, 1, 2])
        #expect(steps.map(\.state) == [.done, .active, .pending])
    }

    @Test func shortNoticeIsItsOwnLabel() {
        let n = FNoticeContent.make(level: "info", title: nil, message: "Merged back from main")
        #expect(n.label == "Merged back from main")
        #expect(n.body == nil)
        #expect(n.tone == .neutral)
    }

    @Test func longWarningHidesBehindTheChip() {
        let text = String(repeating: "Permission prompt was skipped. ", count: 4)
        let n = FNoticeContent.make(level: "warning", title: nil, message: text)
        #expect(n.label == "Warning")
        #expect(n.body == text.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(n.symbol == "exclamationmark.triangle")
        #expect(n.tone == .warning)
    }

    @Test func notificationUsesItsTitle() {
        let n = FNoticeContent.make(level: nil, title: "Claude Code notice", message: "Body")
        #expect(n.label == "Claude Code notice")
        #expect(n.body == "Body")
    }

    @Test func activityLabelFollowsTheLastItem() {
        #expect(FActivity.label(nil) == "Working")
        #expect(FActivity.label(Self.item(["type": "command_execution", "command": "ls"])) == "Running a command")
        #expect(FActivity.label(Self.item(["type": "command_execution", "command": "ls", "exit_code": 0])) == "Working")
        #expect(FActivity.label(Self.item(["type": "reasoning"])) == "Thinking")
        #expect(FActivity.label(Self.item(["type": "file_change", "path": "a.swift"])) == "Editing a file")
    }

    @Test func workSentence() {
        let items = [Self.item(["type": "command_execution", "command": "a", "exit_code": 0]),
                     Self.item(["type": "command_execution", "command": "b", "exit_code": 1]),
                     Self.item(["type": "file_change", "path": "x"]),
                     Self.item(["type": "web_search", "query": "q"])]
        #expect(TimelineWorkStats(items).sentence == "Ran 2 commands, edited 1 file, used 1 tool, 1 failed")
        #expect(TimelineWorkStats([Self.item(["type": "reasoning"])]).sentence == "")
    }

    @Test func onlyTheLatestPlanOfATurnStays() {
        let items = [Self.item(["type": "todo_list", "items": []], id: "p1"),
                     Self.item(["type": "command_execution", "command": "ls"], id: "c"),
                     Self.item(["type": "todo_list", "items": []], id: "p2"),
                     Self.item(["type": "todo_list", "items": []], id: "q1", run: "r2")]
        #expect(TimelinePlanRows.latestPerRun(items).map(\.id) == ["c", "p2", "q1"])
    }

    @Test func planLeavesTheFoldAndRunningFoldHides() {
        let work = [Self.item(["type": "todo_list", "items": []], id: "p"),
                    Self.item(["type": "command_execution", "command": "ls"], id: "c"),
                    Self.item(["type": "assistant_message", "text": "hi"], id: "a")]
        let done = TimelinePlanRows.split(work, running: false, runningWork: .hidden)
        #expect(done.work.map(\.id) == ["c", "a"])
        #expect(done.plan?.id == "p")
        #expect(done.live == nil)
        let live = TimelinePlanRows.split(work, running: true, runningWork: .hidden)
        #expect(live.work.map(\.id) == ["c"])
        #expect(live.plan?.id == "p")
        #expect(live.live?.id == "a")
        let advanced = TimelinePlanRows.split(work, running: true, runningWork: .fold)
        #expect(advanced.work.map(\.id) == ["c"] && advanced.live?.id == "a")
    }

    /// The end of a turn moves nothing (#23): what stands above the answer at the end is there from its first word.
    @Test func theFoldKeepsItsPlaceAboveTheAnswerWhileItIsWritten() {
        let command = Self.item(["type": "command_execution", "command": "ls"], id: "c")
        let answer = Self.item(["type": "assistant_message", "text": "hi", "streaming": true], id: "a")
        let later = Self.item(["type": "command_execution", "command": "pwd"], id: "d")
        for mode in [TimelineRunningWork.hidden, .steps, .fold] {
            // No step before the answer: an empty fold keeps the place of the "Worked for" to come.
            let plain = TimelinePlanRows.split([answer], running: true, runningWork: mode)
            #expect(plain.keepsPlace && plain.work.isEmpty && plain.live?.id == "a")
            let worked = TimelinePlanRows.split([command, answer], running: true, runningWork: mode)
            #expect(!worked.keepsPlace && worked.work.map(\.id) == ["c"] && worked.live?.id == "a")
            // Nothing written yet, or a finished turn: no empty fold.
            #expect(!TimelinePlanRows.split([command], running: true, runningWork: mode).keepsPlace)
            #expect(!TimelinePlanRows.split([], running: false, runningWork: mode).keepsPlace)
        }
        // Closed steps show nothing before there is an answer, and a step after it adds nothing above it.
        #expect(TimelinePlanRows.split([command], running: true, runningWork: .hidden).work.isEmpty)
        #expect(TimelinePlanRows.split([command, answer, later], running: true, runningWork: .hidden).work.map(\.id) == ["c"])
        #expect(TimelinePlanRows.split([answer, later], running: true, runningWork: .hidden).keepsPlace)
    }

    /// The end of a turn comes a frame before its checkpoint: the place above the answer is kept between the two (#23).
    @Test func thePlaceIsKeptUntilTheCheckpointOfAnEndedTurn() {
        let command = Self.item(["type": "command_execution", "command": "ls"], id: "c")
        #expect(TimelinePlanRows.split([], running: false, runningWork: .hidden, justEnded: true).keepsPlace)
        #expect(!TimelinePlanRows.split([command], running: false, runningWork: .hidden, justEnded: true).keepsPlace)
    }

    /// The empty fold and the "Worked for" of a turn with no step are one row: replaced, it moved the answer.
    @Test func theCheckpointOfATurnDoesNotRenameItsFold() {
        let command = Self.item(["type": "command_execution", "command": "ls"], id: "c")
        let end = Self.item(["type": "checkpoint", "checkpoint_id": "cp", "git_ref": "none", "added": 0, "removed": 0], id: "cp")
        #expect(TimelinePlanRows.foldId("r", [end]) == TimelinePlanRows.foldId("r", []))
        #expect(TimelinePlanRows.foldId("r", [command, end]) == "work_r_c")
        #expect(TimelinePlanRows.foldId("r", [end, command]) == "work_r_c")
    }

    @Test func rowsThatSomethingFollowsAreOverInSimpleMode() {
        func runs(_ mode: TimelineRunningWork, next: Int, run: String = "r1") -> Bool {
            TimelinePlanRows.stillRuns(run, workingRunId: "r1", next: next, count: 4, runningWork: mode)
        }
        #expect(runs(.hidden, next: 4) && runs(.steps, next: 4) && runs(.fold, next: 4))
        #expect(!runs(.hidden, next: 2) && !runs(.steps, next: 2) && runs(.fold, next: 2))
        #expect(!runs(.hidden, next: 4, run: "r0"))
    }

    @Test func aRunningFoldSaysWhatItDidAndNeverWorking() {
        let ended = Self.item(["type": "command_execution", "command": "a", "exit_code": 0])
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([ended])) == "Ran 1 command")
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([Self.item(["type": "reasoning"])])) == "Steps")
    }

    /// #9: "Ran 1 command" stood over a command that was still running.
    @Test func aFoldWithARunningStepIsInThePresentTense() {
        let running = Self.item(["type": "command_execution", "command": "a"])
        let failed = Self.item(["type": "command_execution", "command": "b", "exit_code": 1])
        let edit = Self.item(["type": "file_change", "path": "x", "status": "completed"])
        let search = Self.item(["type": "web_search", "query": "q", "status": "running"])
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([running])) == "Running 1 command")
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([failed, edit, running])) == "Running 2 commands, editing 1 file, 1 failed")
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([failed, search])) == "Running 1 command, using 1 tool, 1 failed")
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([failed, edit])) == "Ran 1 command, edited 1 file, 1 failed")
        // A sub-agent at work is not one of the steps the header counts.
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([failed, Self.item(["type": "subagent", "status": "running"])])) == "Ran 1 command, 1 failed")
        // The turn is over: a step without an end does not run any more.
        #expect(TimelineWorkStats([running]).sentence == "Ran 1 command")
        // A stopped command, and one left in the background, do not hold the header.
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([Self.item(["type": "command_execution", "command": "a", "duration_ms": 40])])) == "Ran 1 command")
        #expect(TimelineWorkLabels.soFar(TimelineWorkStats([Self.item(["type": "command_execution", "command": "a", "background": true])])) == "Ran 1 command")
    }

    @Test func openedStepsKeepTheirOrder() {
        let command = Self.item(["type": "command_execution", "command": "ls"], id: "c")
        let note = Self.item(["type": "assistant_message", "text": "hi"], id: "a")
        let thought = Self.item(["type": "reasoning", "text": "hm"], id: "t")
        // The answer being written stands under the steps, as when they are closed.
        let writing = TimelinePlanRows.split([command, note], running: true, runningWork: .steps)
        #expect(writing.work.map(\.id) == ["c"])
        #expect(writing.live?.id == "a")
        // A note followed by another step stays in its place, shown once.
        let going = TimelinePlanRows.split([command, note, thought], running: true, runningWork: .steps)
        #expect(going.work.map(\.id) == ["c", "a", "t"])
        #expect(going.live == nil)
    }

    @Test func runningWorkFollowsTheModeAndTheTap() {
        #expect(TimelineRunningWork.of(usesActivityRow: false, activityOpen: true) == .fold)
        #expect(TimelineRunningWork.of(usesActivityRow: true, activityOpen: false) == .hidden)
        #expect(TimelineRunningWork.of(usesActivityRow: true, activityOpen: true) == .steps)
    }

    @Test func theWorkingRowOpensOnlyWhenTheTurnHasSteps() {
        let sent = Self.item(["type": "user_message", "text": "go"], id: "u")
        let plan = Self.item(["type": "todo_list", "items": []], id: "p")
        let note = Self.item(["type": "assistant_message", "text": "hi"], id: "a")
        let thought = Self.item(["type": "reasoning", "text": "hm"], id: "t")
        let run = sent.runId
        #expect(!TimelinePlanRows.hasSteps([sent, plan, note], runId: run))
        #expect(TimelinePlanRows.hasSteps([sent, thought], runId: run))
        #expect(TimelinePlanRows.hasSteps([sent, Self.item(["type": "web_search", "query": "q"], id: "w")], runId: run))
        #expect(TimelinePlanRows.hasSteps([sent, note, Self.item(["type": "assistant_message", "text": "two"], id: "b")], runId: run))
        #expect(!TimelinePlanRows.hasSteps([sent, thought], runId: "another"))
        #expect(!TimelinePlanRows.hasSteps([sent, thought], runId: nil))
    }
}
