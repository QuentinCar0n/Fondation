@testable import FondationKit
import Testing

/// Where a step stands, and the words made from it (#9).
struct StepStateTests {
    private func item(_ kind: [String: Any], id: String = "i") -> TurnItem { FondationTimelineStyleTests.item(kind, id: id) }

    @Test func aStepWithoutAnEndRunsOnlyWhileItsTurnWorks() {
        let open = item(["type": "command_execution", "command": "sleep 60"])
        #expect(open.shownStepState(workingRunId: open.runId) == .running)
        #expect(open.shownStepState(workingRunId: nil) == nil)
        #expect(open.shownStepState(workingRunId: "another") == nil)
        let ended = item(["type": "command_execution", "command": "false", "exit_code": 1, "duration_ms": 3])
        #expect(ended.shownStepState(workingRunId: nil) == .failed)
    }

    @Test func aCommandWithoutOutputNeverSaysThatItEnded() {
        let running = item(["type": "command_execution", "command": "sleep 60"])
        #expect(running.stepState == .running && CommandOutputWords.empty(running) == "Running, no output yet")
        let stopped = item(["type": "command_execution", "command": "sleep 60", "duration_ms": 900])
        #expect(stopped.stepState == .stopped && CommandOutputWords.empty(stopped) == "Stopped")
        let failed = item(["type": "command_execution", "command": "false", "exit_code": 2, "duration_ms": 9])
        #expect(failed.stepState == .failed && CommandOutputWords.empty(failed) == "Exit code 2")
        #expect(CommandOutputWords.empty(item(["type": "command_execution", "command": "true", "exit_code": 0])) == "No output.")
    }

    @Test func toolsAndEditsReadTheirStatus() {
        #expect(item(["type": "dynamic_tool", "name": "x", "status": "running"]).stepState == .running)
        #expect(item(["type": "dynamic_tool", "name": "x", "status": "completed"]).stepState == .done)
        #expect(item(["type": "file_change", "path": "a", "status": "failed"]).stepState == .failed)
        #expect(item(["type": "file_change", "path": "a", "status": "modified"]).stepState == .done)
        #expect(item(["type": "web_search", "query": "q"]).stepState == nil)
        #expect(item(["type": "web_search", "query": "q", "status": "running"]).stepState == .running)
        #expect(item(["type": "file_search", "query": "q", "status": "completed"]).stepState == .done)
        #expect(item(["type": "file_search", "query": "q", "status": "stopped"]).stepState == .stopped)
    }

    @Test func aSearchThatEndedIsNoLongerWhatTheAgentDoes() {
        func label(_ kind: [String: Any]) -> String { FActivity.label(in: [item(kind)], runId: "r1", naming: true) }
        #expect(label(["type": "web_search", "query": "q", "status": "running"]) == "Searching the web")
        #expect(label(["type": "web_search", "query": "q", "status": "completed"]) == "Working")
        #expect(label(["type": "file_search", "query": "q"]) == "Searching files")
    }

    @Test func aCommandLeftInTheBackgroundNeitherRunsNorEnded() {
        let server = item(["type": "command_execution", "command": "npm run dev", "background": true])
        #expect(server.stepState == nil && server.shownStepState(workingRunId: "r1") == nil)
        #expect(CommandOutputWords.empty(server) == "Started in the background")
        #expect(FActivity.label(in: [server], runId: "r1", naming: true) == "Working")
        #expect(ThreadStatusLine.currentStep([server], runId: "r1") == nil)
        #expect(!TimelineToolCallFilter.running(server, workingRunId: "r1"))
    }

    @Test func theClosedLineNamesTheRunningCommand() {
        let test = item(["type": "command_execution", "command": "swift test\n--filter X"], id: "a")
        #expect(FActivity.label(in: [test], runId: "r1", naming: true) == "Running swift test")
        #expect(FActivity.label(in: [test], runId: "r1", naming: false) == "Running a command")
        // The card of an approval stands after the row of its command.
        let card = item(["type": "approval_request", "request_id": "q", "title": "Run"], id: "b")
        #expect(FActivity.label(in: [test, card], runId: "r1", naming: true) == "Running swift test")
        // Two commands at once, the last one ends first.
        let ended = item(["type": "command_execution", "command": "ls", "exit_code": 0], id: "c")
        #expect(FActivity.label(in: [test, ended], runId: "r1", naming: true) == "Running swift test")
        #expect(FActivity.label(in: [ended], runId: "r1", naming: true) == "Working")
        // A turn that just started: the message of the person says nothing about the work.
        #expect(FActivity.label(in: [test, item(["type": "user_message", "text": "go"], id: "u")], runId: "r2", naming: true) == "Working")
        #expect(FActivity.label(in: [test, item(["type": "reasoning"], id: "t")], runId: "r1", naming: true) == "Thinking")
    }

    @Test func aStepThatEndedIsNoLongerTheCurrentOne() {
        let edit = item(["type": "file_change", "path": "/a/New.swift", "status": "modified"], id: "e")
        let long = item(["type": "command_execution", "command": "npm run dev"], id: "l")
        let ended = item(["type": "command_execution", "command": "npm install", "exit_code": 0], id: "c")
        #expect(ThreadStatusLine.currentStep([edit, ended], runId: "r1") == nil)
        #expect(ThreadStatusLine.currentStep([long, ended], runId: "r1") == "Running npm run dev")
        #expect(ThreadStatusLine.currentStep([ended, edit], runId: "r1") == "Editing New.swift")
    }

    @Test func advancedModeShowsTheAnswerWhileItIsWritten() {
        let command = item(["type": "command_execution", "command": "ls"], id: "c")
        let answer = item(["type": "assistant_message", "text": "hi", "streaming": true], id: "a")
        let writing = TimelinePlanRows.split([command, answer], running: true, runningWork: .fold)
        #expect(writing.work.map(\.id) == ["c"] && writing.live?.id == "a")
        // A plain answer has no section at all.
        let plain = TimelinePlanRows.split([answer], running: true, runningWork: .fold)
        #expect(plain.work.isEmpty && plain.live?.id == "a")
    }
}
