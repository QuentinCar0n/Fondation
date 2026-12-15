import XCTest
@testable import FondationKit

/// Résumé "Worked for" en icônes et dernière réponse à barre d'actions fixe (Mac).
final class TimelineWorkSummaryTests: XCTestCase {
    private func item(_ id: String, run: String = "r1", _ kind: String) throws -> TurnItem {
        let json = """
        {"id":"\(id)","thread_id":"t","run_id":"\(run)","ordinal":0,"created_at_ms":0,"updated_at_ms":0,"kind":\(kind)}
        """
        return try JSONDecoder().decode(TurnItem.self, from: Data(json.utf8))
    }

    func testStatsCountCommandsFilesLinesToolsAndFailures() throws {
        let items = try [
            item("a", #"{"type":"command_execution","command":"ls","exit_code":0}"#),
            item("b", #"{"type":"command_execution","command":"false","exit_code":1}"#),
            item("c", #"{"type":"file_change","path":"x.swift","added":5,"removed":2}"#),
            item("d", #"{"type":"file_change","path":"x.swift","added":1,"removed":0}"#),
            item("e", #"{"type":"file_change","path":"y.swift","added":0,"removed":3}"#),
            item("f", #"{"type":"web_search"}"#),
            item("g", #"{"type":"reasoning","text":"…"}"#),
        ]
        let s = TimelineWorkStats(items)
        XCTAssertEqual(s.commands, 2)
        XCTAssertEqual(s.failed, 1)
        XCTAssertEqual(s.files, 2, "same path counts once")
        XCTAssertEqual(s.added, 6)
        XCTAssertEqual(s.removed, 5)
        XCTAssertEqual(s.tools, 1)
        XCTAssertFalse(s.isEmpty)
        XCTAssertTrue(TimelineWorkStats([try item("r", #"{"type":"reasoning","text":"x"}"#)]).isEmpty)
    }

    func testLatestAssistantSkipsStreamingAndWorkingRun() throws {
        let items = try [
            item("u1", #"{"type":"user_message","text":"hi"}"#),
            item("a1", #"{"type":"assistant_message","text":"one"}"#),
            item("a2", run: "r2", #"{"type":"assistant_message","text":"two"}"#),
        ]
        XCTAssertEqual(TimelineLatestAssistant.id(items: items, workingRunId: nil), "a2")
        XCTAssertNil(TimelineLatestAssistant.id(items: items, workingRunId: "r2"), "run still working")
        let streaming = try items + [item("a3", run: "r3", #"{"type":"assistant_message","text":"…","streaming":true}"#)]
        XCTAssertNil(TimelineLatestAssistant.id(items: streaming, workingRunId: nil))
        XCTAssertNil(TimelineLatestAssistant.id(items: [items[0]], workingRunId: nil))
    }
}
