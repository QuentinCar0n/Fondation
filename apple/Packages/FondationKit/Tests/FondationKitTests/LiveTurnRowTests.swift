import Foundation
import Testing
@testable import FondationKit

/// When the live line shows at the end of a chat (issue #23).
@MainActor
struct LiveTurnRowTests {
    static func page(_ run: String, last kind: [String: Any]?, itemRun: String = "r1") -> TimelinePage {
        var state: [String: Any] = ["kind": run]
        if run != "idle" { state["run_id"] = "r1"; state["started_at_ms"] = 1 }
        let items = kind.map { [ThreadStatusLineTests.item("a", run: itemRun, ordinal: 1, $0)] } ?? []
        return TimelinePage(thread: ThreadStatusLineTests.thread(run: state), items: items, hasEarlier: false,
                            gapBeforeOrdinal: nil, totalItems: UInt64(items.count))
    }

    static func answer(streaming: Bool) -> [String: Any] {
        ["type": "assistant_message", "text": "Done.", "streaming": streaming]
    }

    @Test func nothingShowsUnderAFinishedAnswer() {
        #expect(!AgentThinkingIndicator.shows(Self.page("running", last: Self.answer(streaming: false))))
        #expect(!AgentThinkingIndicator.shows(Self.page("awaiting_checkpoint", last: Self.answer(streaming: false))))
        #expect(!AgentThinkingIndicator.shows(Self.page("running", last: Self.answer(streaming: true))))
        #expect(!AgentThinkingIndicator.shows(Self.page("idle", last: Self.answer(streaming: false))))
    }

    @Test func theLineShowsWhileTheAgentWorks() {
        #expect(AgentThinkingIndicator.shows(Self.page("starting", last: nil)))
        #expect(AgentThinkingIndicator.shows(Self.page("running", last: ["type": "user_message", "text": "Hi"])))
        #expect(AgentThinkingIndicator.shows(Self.page("running", last: ["type": "command_execution", "command": "ls"])))
        #expect(AgentThinkingIndicator.shows(Self.page("running", last: Self.answer(streaming: false), itemRun: "r0")),
                "the answer of the turn before is not the answer of this one")
    }

    @Test func onlyAnAnswerBeingWrittenSaysWriting() {
        #expect(FActivity.label(FondationTimelineStyleTests.item(Self.answer(streaming: true))) == "Writing")
        #expect(FActivity.label(FondationTimelineStyleTests.item(Self.answer(streaming: false))) == "Working")
    }

    @Test func aTextThatIsNotFollowedByAStepBringsTheLineBackAfterAPause() {
        #expect(AgentThinkingIndicator.presence(Self.page("running", last: Self.answer(streaming: false))) == .afterPause)
        #expect(AgentThinkingIndicator.presence(Self.page("awaiting_checkpoint", last: Self.answer(streaming: false))) == .hidden)
    }

    /// One chevron at a time (#7, #23): the fold above an answer has it, the live line has it before and after.
    @Test func theLiveLineOpensTheStepsOnlyWhileNoAnswerEndsTheChat() {
        let command = ThreadStatusLineTests.item("c", run: "r1", ordinal: 1, ["type": "command_execution", "command": "ls"])
        let answer = ThreadStatusLineTests.item("a", run: "r1", ordinal: 2, Self.answer(streaming: true))
        let next = ThreadStatusLineTests.item("d", run: "r1", ordinal: 3, ["type": "command_execution", "command": "pwd"])
        let before = ThreadStatusLineTests.item("b", run: "r0", ordinal: 0, Self.answer(streaming: false))
        for open in [false, true] {
            #expect(TimelinePlanRows.lineOpensSteps([before, command], runId: "r1", open: open))
            #expect(!TimelinePlanRows.lineOpensSteps([before, command, answer], runId: "r1", open: open))
            #expect(TimelinePlanRows.lineOpensSteps([before, command, answer, next], runId: "r1", open: open))
        }
        #expect(!TimelinePlanRows.lineOpensSteps([before], runId: "r1", open: false))
    }

    @Test func openedStepsDoNotKeepTheLineUnderAnAnswerBeingWritten() {
        let folds = WorkFoldExpansion.shared
        folds.setActivityOpen(true, runId: "r1")
        defer { folds.setActivityOpen(false, runId: "r1") }
        #expect(AgentThinkingIndicator.presence(Self.page("running", last: Self.answer(streaming: true))) == .writing)
        #expect(AgentThinkingIndicator.presence(Self.page("running", last: Self.answer(streaming: false))) == .afterPause)
    }

    /// The text of a streamed answer grows outside of the page: a long answer is not one that stopped (#7).
    @Test func aStreamedAnswerGrowsWhileItsPageStays() {
        let page = Self.page("running", last: Self.answer(streaming: true))
        let shown = page.items[0]
        let stream = TimelineLiveStream.shared
        defer { stream.retain(threads: []) }
        #expect(AgentThinkingIndicator.written(page) == "Done.".utf8.count)
        #expect(stream.absorb(id: shown.id, threadId: shown.threadId, type: "assistant_message", streaming: true,
                              updatedAtMs: shown.updatedAtMs + 1, text: "Done. And more.", current: page))
        #expect(AgentThinkingIndicator.written(page) == "Done. And more.".utf8.count)
    }

    @Test func aTextStoppedOnceItStandsStillForTwoSeconds() {
        var text = TextStillness(length: 5)
        // Eight reads of 250 ms, then it grows, and eight more.
        let reads = (Array(repeating: 5, count: 8) + Array(repeating: 6, count: 9)).map { text.stopped(at: $0) }
        #expect(reads == Array(repeating: false, count: 7) + [true] + Array(repeating: false, count: 8) + [true])
    }

    // MARK: an older run state never replaces a newer one

    static func thread(_ run: String, updated: Int64) -> ThreadSummary {
        let state: [String: Any] = run == "idle" ? [:] : ["run_id": "r1", "started_at_ms": 1]
        let json: [String: Any] = [
            "id": "t1", "project_id": "p1", "title": "Fix tests", "provider_instance_id": "claude",
            "runtime_mode": "auto", "interaction_mode": "default",
            "run_state": state.merging(["kind": run]) { $1 },
            "updated_at_ms": updated, "last_seq": 0, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0,
        ]
        return try! JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    static func page(_ thread: ThreadSummary) -> TimelinePage {
        TimelinePage(thread: thread, items: [StreamApplyTests.item("a", ordinal: 1)], hasEarlier: false,
                     gapBeforeOrdinal: nil, totalItems: 1)
    }

    @Test func aPageReadBeforeTheEndOfTheTurnKeepsTheTurnEnded() {
        let kept = FondationStoreViewModel.keepingNewerItems(Self.page(Self.thread("running", updated: 5)),
                                                             over: Self.page(Self.thread("idle", updated: 9)))
        #expect(kept.thread.runState.kind == "idle")
        let next = FondationStoreViewModel.keepingNewerItems(Self.page(Self.thread("running", updated: 12)),
                                                             over: Self.page(Self.thread("idle", updated: 9)))
        #expect(next.thread.runState.kind == "running")
    }

    @Test func aLateThreadEventDoesNotStartTheTurnAgain() {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        store.selectedThreadId = "t1"
        store.currentPage = Self.page(Self.thread("idle", updated: 9))
        func event(_ run: String, _ updated: Int64) -> [String: Any] {
            ["id": "t1", "project_id": "p1", "title": "Fix tests", "provider_instance_id": "claude",
             "runtime_mode": "auto", "interaction_mode": "default",
             "run_state": ["kind": run, "run_id": "r1", "started_at_ms": 1],
             "updated_at_ms": updated, "last_seq": 0, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0]
        }
        store.applyStreamedThread(event("running", 5))
        #expect(store.currentPage?.thread.runState.kind == "idle")
        store.applyStreamedThread(event("running", 12))
        #expect(store.currentPage?.thread.runState.kind == "running")
    }

    // MARK: what VoiceOver hears

    @Test func aTextThatGrowsAfterItWasReadIsReadFromWhereItStopped() {
        let old = [StreamApplyTests.item("a", ordinal: 1, text: "First.")]
        let new = [StreamApplyTests.item("a", ordinal: 1, updated: 1, text: "First.\n\nSecond.")]
        #expect(ScreenReaderStatus.announcements(oldStatus: "Working", newStatus: "Working", oldItems: old, newItems: new,
                                                 mode: .statusAndMessages) == ["Second."])
    }
}
