import Foundation
import Testing
@testable import FondationKit

/// "Tool calls in chat" and "Response streaming" (TimelineDisplayPrefs.swift).
struct TimelineDisplayPrefsTests {
    static func item(_ id: String, run: String = "r1", _ kind: [String: Any]) -> TurnItem {
        let o: [String: Any] = ["id": id, "thread_id": "t1", "run_id": run, "ordinal": 1,
                                "created_at_ms": 0, "updated_at_ms": 0, "kind": kind]
        return try! JSONDecoder().decode(TurnItem.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    static let items: [TurnItem] = [
        item("u", ["type": "user_message", "text": "Go"]),
        item("think", ["type": "reasoning", "text": "Hmm"]),
        item("ok", ["type": "command_execution", "command_id": "c1", "command": "ls", "exit_code": 0]),
        item("ko", ["type": "command_execution", "command_id": "c2", "command": "make", "exit_code": 2]),
        item("note", ["type": "assistant_message", "text": "Looking"]),
        item("edit", ["type": "file_change", "path": "a.swift", "added": 1, "removed": 0, "status": "modified"]),
        item("ask", ["type": "approval_request", "request_id": "q"]),
        item("final", ["type": "assistant_message", "text": "Done"]),
    ]

    @Test func showAllKeepsEverything() {
        #expect(TimelineToolCallFilter.visible(Self.items, mode: .showAll, workingRunId: nil).map(\.id) == Self.items.map(\.id))
    }

    @Test func hideSuccessfulKeepsFailuresAndMessages() {
        let ids = TimelineToolCallFilter.visible(Self.items, mode: .hideSuccessful, workingRunId: nil).map(\.id)
        #expect(ids == ["u", "think", "ko", "note", "ask", "final"])
    }

    @Test func hideSuccessfulKeepsTheCommandStillRunning() {
        let running = Self.item("run", ["type": "command_execution", "command_id": "c3", "command": "sleep 9"])
        #expect(TimelineToolCallFilter.visible([running], mode: .hideSuccessful, workingRunId: "r1").count == 1)
        #expect(TimelineToolCallFilter.visible([running], mode: .hideSuccessful, workingRunId: nil).isEmpty)
    }

    @Test func zenShowsOnlyFinalAnswersAndWhatNeedsTheUser() {
        let ids = TimelineToolCallFilter.visible(Self.items, mode: .zen, workingRunId: nil).map(\.id)
        #expect(ids == ["u", "ask", "final"])
    }

    @Test func storedValuesFallBackToDefaults() {
        #expect(ToolCallsInChat(stored: nil) == .showAll)
        #expect(ToolCallsInChat(stored: "zen") == .zen)
        #expect(ResponseStreaming(stored: "bogus") == .paragraph)
        #expect(ResponseStreaming(stored: "turn") == .turn)
    }

    @Test func turnModeShowsNothingWhileStreaming() {
        #expect(ResponseStreaming.turn.visibleText("Hello\n\nWorld") == "")
    }

    @Test func paragraphModeShowsFinishedParagraphs() {
        #expect(ResponseStreaming.finishedBlocks("Hello wor") == "")
        #expect(ResponseStreaming.finishedBlocks("First one.\n\nSecond") == "First one.")
        #expect(ResponseStreaming.finishedBlocks("A\n\nB\n\nC") == "A\n\nB")
    }

    @Test func paragraphModeWaitsForTheClosingFence() {
        let open = "Intro.\n\n```swift\nlet a = 1\n\nlet b = 2\n"
        #expect(ResponseStreaming.finishedBlocks(open) == "Intro.")
        let closed = open + "```\nAfter"
        #expect(ResponseStreaming.finishedBlocks(closed) == "Intro.\n\n```swift\nlet a = 1\n\nlet b = 2\n```")
    }
}

/// "Diff colors" (DiffColors.swift).
struct DiffColorChoiceTests {
    @Test func storedChoiceSelectsTheColors() {
        #expect(DiffColorChoice(stored: nil) == .redGreen)
        #expect(DiffColorChoice(stored: "bogus") == .redGreen)
        let blue = DiffColorChoice(stored: "blue-orange")
        #expect(blue == .blueOrange)
        #expect(blue.addedHex == 0x3B82F6 && blue.removedHex == 0xF97316)
        #expect(DiffColorChoice.redGreen.addedHex == 0x7DCA96 && DiffColorChoice.redGreen.removedHex == 0xE5646B)
    }
}

/// Pull request links and proactive panels (PullRequestLinks.swift).
struct PullRequestLinksTests {
    @Test func findsThePullRequestNumberOfHostLinks() {
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/o/r/pull/42")!) == 42)
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/o/r/pull/42/files#diff")!) == 42)
        #expect(PullRequestLinks.number(in: URL(string: "https://gitlab.com/g/r/-/merge_requests/7")!) == 7)
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/o/r/issues/42")!) == nil)
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/pull/42")!) == nil)
        #expect(PullRequestLinks.number(in: URL(string: "file:///o/r/pull/42")!) == nil)
    }

    @Test func linkedPullRequestComesFirstThenLargeEdits() {
        #expect(ProactivePanels.panel(hasLinkedPullRequest: true, files: 0, lines: 0) == .pullRequest)
        #expect(ProactivePanels.panel(hasLinkedPullRequest: false, files: 3, lines: 4) == .changes)
        #expect(ProactivePanels.panel(hasLinkedPullRequest: false, files: 1, lines: 50) == .changes)
        #expect(ProactivePanels.panel(hasLinkedPullRequest: false, files: 2, lines: 49) == nil)
    }

    @Test func countsTheRunsFileChanges() {
        let items = [
            TimelineDisplayPrefsTests.item("a", ["type": "file_change", "path": "a", "added": 10, "removed": 2, "status": "modified"]),
            TimelineDisplayPrefsTests.item("b", ["type": "file_change", "path": "a", "added": 1, "removed": 0, "status": "modified"]),
            TimelineDisplayPrefsTests.item("c", run: "r2", ["type": "file_change", "path": "b", "added": 99, "removed": 0, "status": "added"]),
        ]
        let c = ProactivePanels.changes(of: items, runId: "r1")
        #expect(c.files == 1 && c.lines == 13)
    }
}
