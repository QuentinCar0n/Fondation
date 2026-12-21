import XCTest
@testable import FondationKit

final class AgentRunRowTests: XCTestCase {
    func testStatusLineSaysWhatTheAgentDoes() {
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(AgentRunText.status(.working, startedAt: start, endedAt: nil, now: start.addingTimeInterval(130), note: nil), "Working · 2m 10s")
        XCTAssertEqual(AgentRunText.status(.working, startedAt: nil, endedAt: nil, now: start, note: nil), "Working")
        XCTAssertEqual(AgentRunText.status(.waiting, startedAt: start, endedAt: nil, now: start, note: "on Mac mini"), "Waiting for you · on Mac mini")
        XCTAssertEqual(AgentRunText.status(.completed, startedAt: start, endedAt: start.addingTimeInterval(65), now: start, note: nil), "Done in 1m 5s")
        XCTAssertEqual(AgentRunText.status(.completed, startedAt: nil, endedAt: nil, now: start, note: nil), "Done")
    }

    func testTitleDropsTheRolePrefixUntilTheModelTitleArrives() {
        XCTAssertEqual(AgentRunText.cleanTitle("[Explore] Map the repo", role: "Explore"), "Map the repo")
        XCTAssertEqual(AgentRunText.cleanTitle("Fix reconnect skeleton", role: "Explore"), "Fix reconnect skeleton")
        XCTAssertEqual(AgentRunText.cleanTitle(nil, role: "Reviewer"), "Reviewer")
        XCTAssertEqual(AgentRunText.cleanTitle("[x]", role: nil), "Subagent")
    }

    func testCardStatusMapsToARowState() {
        XCTAssertEqual(AgentRunState(cardStatus: nil), .working)
        XCTAssertEqual(AgentRunState(cardStatus: "pending"), .working)
        XCTAssertEqual(AgentRunState(cardStatus: "waiting"), .waiting)
        XCTAssertEqual(AgentRunState(cardStatus: "completed"), .completed)
        XCTAssertEqual(AgentRunState(cardStatus: "failed"), .failed)
        XCTAssertEqual(AgentRunState(cardStatus: "cancelled"), .stopped)
        XCTAssertEqual(AgentRunState(cardStatus: "waiting_for_input"), .waiting)
        XCTAssertEqual(AgentRunState(cardStatus: "waiting_to_start"), .queued)
        XCTAssertEqual(AgentRunState(cardStatus: "paused"), .paused)
        XCTAssertEqual(AgentRunState(cardStatus: "waiting_for_slot"), .waitingForSlot)
        XCTAssertEqual(AgentRunText.status(.waitingForSlot, startedAt: nil, endedAt: nil, now: Date(), note: nil), "Waiting for a slot")
    }

    func testCoordinatorCardWordsMatchTheDaemonValues() {
        XCTAssertEqual(SubagentCardState.waitNote("user_input"), "Has a question")
        XCTAssertEqual(SubagentCardState.waitNote("approval"), "Needs approval")
        XCTAssertNil(SubagentCardState.waitNote(nil))
        XCTAssertEqual(SubagentCardState.outcomeLabel("completed"), "Done")
        XCTAssertEqual(SubagentCardState.outcomeLabel("failed"), "Failed")
        XCTAssertEqual(SubagentCardState.outcomeLabel("cancelled"), "Stopped")
    }
}
