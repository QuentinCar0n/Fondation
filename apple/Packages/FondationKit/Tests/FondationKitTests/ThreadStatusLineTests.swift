import Foundation
import Testing
@testable import FondationKit

/// The live status line above the composer ([THR-1], [IOS-4]): state, step, placeholder.
struct ThreadStatusLineTests {
    static func thread(run: [String: Any], pending: Int = 0, requestKind: String? = nil) -> ThreadSummary {
        var json: [String: Any] = [
            "id": "t1", "project_id": "p1", "title": "Fix tests", "provider_instance_id": "claude",
            "runtime_mode": "auto", "interaction_mode": "default", "run_state": run,
            "updated_at_ms": 1, "last_seq": 0, "pending_approvals": pending, "diff_added": 0, "diff_removed": 0,
        ]
        if let requestKind { json["pending_request_kind"] = requestKind }
        return try! JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }

    static func item(_ id: String, run: String = "r1", ordinal: UInt64, _ kind: [String: Any]) -> TurnItem {
        let json: [String: Any] = [
            "id": id, "thread_id": "t1", "run_id": run, "ordinal": ordinal,
            "created_at_ms": 1, "updated_at_ms": 1, "kind": kind,
        ]
        return try! JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func idleThreadHasNoLine() {
        #expect(ThreadStatusLine.of(thread: Self.thread(run: ["kind": "idle"]), items: []) == nil)
        #expect(ThreadStatusLine.of(thread: nil, items: []) == nil)
    }

    @Test func workingShowsTimerStartAndCurrentStep() {
        let t = Self.thread(run: ["kind": "running", "run_id": "r1", "started_at_ms": 1_000_000])
        let items = [
            Self.item("a", ordinal: 1, ["type": "command_execution", "command_id": "c1", "command": "swift test\n--filter X"]),
        ]
        let line = ThreadStatusLine.of(thread: t, items: items)
        #expect(line?.kind == .working)
        #expect(line?.title == "Working")
        #expect(line?.detail == "Running swift test")
        #expect(line?.startedAt == Date(timeIntervalSince1970: 1000))
        #expect(line?.status == .working)
    }

    @Test func stepIgnoresOlderRunsAndPrefersActiveTodo() {
        let older = Self.item("o", run: "r0", ordinal: 1, ["type": "file_change", "path": "/a/b/Old.swift", "status": "done"])
        #expect(ThreadStatusLine.currentStep([older], runId: "r1") == nil)
        let items = [
            Self.item("t", ordinal: 2, ["type": "todo_list", "items": [
                ["title": "Read code", "status": "completed"], ["title": "Run tests", "status": "in_progress"],
            ]]),
            Self.item("f", ordinal: 3, ["type": "file_change", "path": "/a/b/New.swift", "status": "done"]),
        ]
        #expect(ThreadStatusLine.currentStep(items, runId: "r1") == "Run tests")
        #expect(ThreadStatusLine.currentStep([items[1]], runId: "r1") == "Editing New.swift")
    }

    /// A media names its tool as its run (#29): the work before it still says what the agent does.
    @Test func aMediaDoesNotHideTheStepBeforeIt() {
        let items = [
            Self.item("f", ordinal: 1, ["type": "file_change", "path": "/a/b/New.swift", "status": "done"]),
            Self.item("m", run: "media_send", ordinal: 2, ["type": "media", "media": [[String: Any]]()]),
        ]
        #expect(ThreadStatusLine.currentStep(items, runId: "r1") == "Editing New.swift")
    }

    @Test func openApprovalNeedsYouWithTarget() {
        let t = Self.thread(run: ["kind": "awaiting_input"], pending: 1, requestKind: "approval")
        let card = Self.item("c", ordinal: 4, ["type": "approval_request", "request_id": "req1",
                                               "title": "Run a command", "command": "git push origin main"])
        let line = ThreadStatusLine.of(thread: t, items: [card])
        #expect(line?.kind == .needsApproval)
        #expect(line?.title == "Needs your OK")
        #expect(line?.detail == "git push origin main")
        #expect(line?.status == .needsYou)
        #expect(ThreadStatusLine.openApproval([card])?.kind.requestId == "req1")
        // Without the page (another thread), the summary still says it waits.
        #expect(ThreadStatusLine.of(thread: t, items: [])?.kind == .needsApproval)
    }

    @Test func stripStaysQuietWhileTheCardIsOnThePage() {
        let t = Self.thread(run: ["kind": "awaiting_input"], pending: 1, requestKind: "approval")
        let card = Self.item("c", ordinal: 4, ["type": "approval_request", "request_id": "req1",
                                               "title": "Run a command", "command": "git push origin main"])
        // One signal per state: the card says it, the strip does not repeat it.
        #expect(ThreadStatusLine.strip(thread: t, items: [card]) == nil)
        // No card on the page: the strip is the only signal, it shows.
        #expect(ThreadStatusLine.strip(thread: t, items: [])?.kind == .needsApproval)
        // A running turn shows only inline at the end of the thread, never in the strip (issue #5).
        let w = Self.thread(run: ["kind": "running"])
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(ThreadStatusLine.of(thread: w, items: [], now: now)?.kind == .working)
        #expect(ThreadStatusLine.strip(thread: w, items: [], now: now) == nil)
        #expect(ThreadStatusLine.strip(thread: Self.thread(run: ["kind": "starting"]), items: [], now: now) == nil)
    }

    @Test func questionAndPlaceholders() {
        let q = Self.thread(run: ["kind": "awaiting_input"], requestKind: "user_input")
        #expect(ThreadStatusLine.of(thread: q, items: [])?.title == "Question for you")
        #expect(ThreadStatusLine.composerPlaceholder(q) == "Type your answer")
        let outsideATurn = Self.thread(run: ["kind": "idle"], pending: 1, requestKind: "user_input")
        #expect(ThreadStatusLine.composerPlaceholder(outsideATurn) == nil)
        let a = Self.thread(run: ["kind": "awaiting_input"], pending: 1)
        #expect(ThreadStatusLine.composerPlaceholder(a) == "Answer above, or type to redirect")
        #expect(ThreadStatusLine.largeTextPlaceholder("Answer above, or type to redirect") == "Answer above")
        #expect(ThreadStatusLine.largeTextPlaceholder("Type your answer") == "Type your answer")
        #expect(ThreadStatusLine.composerPlaceholder(Self.thread(run: ["kind": "running"])) == nil)
    }

    @Test func questionCountedAsPendingIsStillAQuestion() {
        // The daemon counts an open question in pending_approvals, with the kind "user_input".
        let q = Self.thread(run: ["kind": "awaiting_input"], pending: 1, requestKind: "user_input")
        #expect(ThreadStatusLine.of(thread: q, items: [])?.kind == .needsAnswer)
        #expect(ThreadStatusLine.of(thread: q, items: [])?.title == "Question for you")
        #expect(ThreadStatusLine.composerPlaceholder(q) == "Type your answer")
        // Its card on the page already asks it: the strip stays quiet.
        let card = Self.item("q", ordinal: 3, ["type": "user_input_request", "request_id": "req2",
                                               "title": "Which transport?"])
        #expect(ThreadStatusLine.of(thread: q, items: [card])?.kind == .needsAnswer)
        #expect(ThreadStatusLine.strip(thread: q, items: [card]) == nil)
        // Without the card on the page, the strip is the only signal.
        #expect(ThreadStatusLine.strip(thread: q, items: [])?.kind == .needsAnswer)
    }

    @Test func onlyAnActionableQuestionReplacesTheComposer() {
        let thread = Self.thread(run: ["kind": "awaiting_input", "run_id": "r1"], pending: 1, requestKind: "user_input")
        let request = ["type": "user_input_request", "request_id": "q1"]
        let live = Self.item("current", ordinal: 2, request)
        let stale = Self.item("old", run: "r0", ordinal: 1, request)
        let answered = Self.item("answered", ordinal: 3, ["type": "user_input_request", "request_id": "q2", "answer": "yes"])
        let approval = Self.item("approval", ordinal: 4, ["type": "approval_request", "request_id": "a1"])
        #expect(ThreadStatusLine.answerCard(thread: thread, items: [stale, live])?.id == "current")
        #expect(ThreadStatusLine.answerCard(thread: thread, items: [stale, answered, approval]) == nil)
        #expect(ThreadStatusLine.answerCard(thread: thread, items: []) == nil)
        #expect(ThreadStatusLine.answerCard(thread: Self.thread(run: ["kind": "running", "run_id": "r1"]), items: [live]) == nil)
        let approving = Self.thread(run: ["kind": "awaiting_input", "run_id": "r1"], pending: 2, requestKind: "approval")
        #expect(ThreadStatusLine.answerCard(thread: approving, items: [approval, live]) == nil)
    }

    @Test func aChatOpensAtItsQuestionAlsoOutsideATurn() {
        let request = ["type": "user_input_request", "request_id": "q1"]
        let outside = Self.item("outside", run: PendingRequest.standaloneRunId, ordinal: 2, request)
        let answered = Self.item("done", run: PendingRequest.standaloneRunId, ordinal: 3, ["type": "user_input_request", "request_id": "q2", "answer": "yes"])
        let stale = Self.item("old", run: "r0", ordinal: 4, request)
        let idle = Self.thread(run: ["kind": "idle"], pending: 1, requestKind: "user_input")
        #expect(ThreadStatusLine.openingQuestion(thread: idle, items: [outside, answered, stale])?.id == "outside")
        #expect(ThreadStatusLine.openingQuestion(thread: idle, items: [answered, stale]) == nil)
        // The composer stays, and a turn that works is followed at its end.
        #expect(ThreadStatusLine.answerCard(thread: idle, items: [outside]) == nil)
        #expect(ThreadStatusLine.openingQuestion(thread: Self.thread(run: ["kind": "running", "run_id": "r1"]), items: [outside]) == nil)
        let waiting = Self.thread(run: ["kind": "awaiting_input", "run_id": "r1"], pending: 1, requestKind: "user_input")
        #expect(ThreadStatusLine.openingQuestion(thread: waiting, items: [Self.item("live", ordinal: 5, request), outside])?.id == "live")
    }

    @Test func aChatOpensAtTheApprovalOfASavedPassword() {
        let request = ["type": "approval_request", "request_id": "secapr_1", "title": "1Password: Fondation would like to use \"X\" for x.test"]
        let page = Self.item("page", run: PendingRequest.standaloneRunId, ordinal: 2, request)
        let idle = Self.thread(run: ["kind": "idle"], pending: 1, requestKind: "approval")
        #expect(ThreadStatusLine.openingQuestion(thread: idle, items: [page, Self.item("after", ordinal: 3, ["type": "assistant_message", "text": "ok"])])?.id == "page")
        let waiting = Self.thread(run: ["kind": "awaiting_input", "run_id": "r1"], pending: 1, requestKind: "approval")
        #expect(ThreadStatusLine.openingQuestion(thread: waiting, items: [Self.item("live", ordinal: 5, request), page])?.id == "live")
        // Decided, in a turn that works, or of another turn: the chat opens at its end.
        let decided = Self.item("done", run: PendingRequest.standaloneRunId, ordinal: 4, request.merging(["decision": "approve_once"]) { $1 })
        #expect(ThreadStatusLine.openingQuestion(thread: idle, items: [decided]) == nil)
        #expect(ThreadStatusLine.openingQuestion(thread: Self.thread(run: ["kind": "running", "run_id": "r1"]), items: [page]) == nil)
        #expect(ThreadStatusLine.openingQuestion(thread: waiting, items: [Self.item("old", run: "r0", ordinal: 6, request)]) == nil)
        // The approval of a command keeps its place at the end, and no approval takes the composer.
        let command = Self.item("command", ordinal: 7, ["type": "approval_request", "request_id": "a1", "command": "ls"])
        #expect(ThreadStatusLine.openingQuestion(thread: waiting, items: [command]) == nil)
        #expect(ThreadStatusLine.answerCard(thread: waiting, items: [Self.item("live", ordinal: 5, request)]) == nil)
    }

    @MainActor @Test func answerWaitsForAllItsAttachmentsButNotOtherQuestions() {
        let drafts = QuestionAnswerAttachments()
        drafts.beginUpload("first")
        drafts.beginUpload("first")
        drafts.endUpload("first")
        #expect(drafts.isUploading("first"))
        #expect(!drafts.isUploading("second"))
        drafts.endUpload("first")
        #expect(!drafts.isUploading("first"))
    }

    @Test func failureRowOwnsRecoveryAndAnOffscreenFailureCanBeLocated() {
        let failed = Self.thread(run: ["kind": "failed", "message": "boom", "run_id": "r1"])
        for code in ["provider_error", "daemon_restarted"] {
            let error = Self.item("e", ordinal: 2, ["type": "error", "code": code, "message": "Failed"])
            #expect(ThreadStatusLine.strip(thread: failed, items: [error], awayFromEnd: false) == nil)
            #expect(ThreadStatusLine.strip(thread: failed, items: [error], awayFromEnd: true)?.kind == .failed)
            #expect(ThreadStatusLine.strip(thread: failed, items: [error], readOnly: true, awayFromEnd: false)?.kind == .readOnly)
        }
        #expect(ThreadStatusLine.strip(thread: failed, items: [], awayFromEnd: false)?.kind == .failed)
        let previous = Self.item("old", run: "r0", ordinal: 1, ["type": "error", "message": "Earlier"])
        #expect(ThreadStatusLine.strip(thread: failed, items: [previous], awayFromEnd: false)?.kind == .failed)
    }

    @Test func failedAndReadOnly() {
        let f = Self.thread(run: ["kind": "failed", "message": "boom"])
        let line = ThreadStatusLine.of(thread: f, items: [])
        #expect(line?.kind == .failed)
        #expect(line?.title == "Failed")
        #expect(line?.detail?.isEmpty == false)
        let ro = ThreadStatusLine.of(thread: f, items: [], readOnly: true)
        #expect(ro?.title == "View only on this connection")
        #expect(ro?.status == nil)
    }

    @Test func announcementHasNoTimer() {
        let line = ThreadStatusLine(kind: .working, title: "Working", detail: "Running tests", startedAt: .now)
        #expect(line.announcement == "Working, Running tests")
    }
}
