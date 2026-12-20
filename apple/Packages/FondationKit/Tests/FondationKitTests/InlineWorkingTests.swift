import Foundation
import Testing
@testable import FondationKit

/// Issue #5: Working shows once, inline. The inline row keeps what the floating pill used to add.
struct InlineWorkingTests {
    typealias T = ThreadStatusLineTests

    @Test func inlineRowCarriesTheStepThePillShowed() {
        let running = T.thread(run: ["kind": "running", "run_id": "r1"])
        let command = T.item("c", ordinal: 2, ["type": "command_execution", "command": "swift test"])
        #expect(InlineWorking.detail(thread: running, items: [command]) == "Running swift test")
        #expect(InlineWorking.detail(thread: running, items: []) == nil)
        // The Claude row already says "Thinking…": no "· Thinking" after it.
        let reasoning = T.item("r", ordinal: 3, ["type": "reasoning"])
        #expect(InlineWorking.detail(thread: running, items: [reasoning]) == nil)
    }

    @Test func inlineRowSaysSettingUpWhileTheTurnStarts() {
        let starting = T.thread(run: ["kind": "starting", "run_id": "r1"])
        #expect(InlineWorking.detail(thread: starting, items: []) == "Setting up")
    }

    @Test func nothingWhenNoTurnRuns() {
        let idle = T.thread(run: ["kind": "idle"])
        let command = T.item("c", ordinal: 2, ["type": "command_execution", "command": "swift test"])
        #expect(InlineWorking.detail(thread: idle, items: [command]) == nil)
    }

    @Test func interruptHintNamesEscOnlyOnTheMac() {
        #if os(macOS)
        #expect(AgentWorkingRow.codexHint(15) == "(15s • esc to interrupt)")
        #expect(AgentWorkingRow.codexHint(nil) == "(esc to interrupt)")
        #else
        #expect(AgentWorkingRow.codexHint(15) == "(15s)")
        #expect(AgentWorkingRow.codexHint(nil) == "")
        #endif
    }
}
