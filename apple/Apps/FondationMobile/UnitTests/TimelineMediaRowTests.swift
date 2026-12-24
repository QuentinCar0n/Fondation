import SwiftUI
import XCTest
@testable import FondationKit
@testable import FondationMobile

/// Pictures, videos and sounds an agent sends keep their own row: no fold hides them (#29).
final class TimelineMediaRowTests: XCTestCase {
    private func item(_ id: String, _ ordinal: Int, run: String = "r1", _ kind: [String: Any]) throws -> TurnItem {
        let json: [String: Any] = ["id": id, "thread_id": "t1", "run_id": run, "ordinal": ordinal,
                                   "created_at_ms": 1, "updated_at_ms": 1, "kind": kind]
        return try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// The daemon gives these items the name of its tool as their run.
    private func media(_ id: String, _ ordinal: Int) throws -> TurnItem {
        let file: [String: Any] = ["media_type": "image", "hash_blake3": id, "filename": "a.png",
                                   "mime": "image/png", "size_bytes": 10, "width": 1206, "height": 2622]
        return try item(id, ordinal, run: "media_send", ["type": "media", "media": [file]])
    }

    private func command(_ id: String, _ ordinal: Int) throws -> TurnItem {
        try item(id, ordinal, ["type": "command_execution", "command": "render", "exit_code": 0])
    }

    func testAMediaIsNeverFoldedAndSplitsTheWorkWhereItCame() throws {
        let blocks = TimelineBlock.build([
            try item("ask", 1, ["type": "user_message", "text": "Show me"]),
            try command("c1", 2), try media("pic", 3), try command("c2", 4),
            try item("end", 5, ["type": "assistant_message", "text": "Done"]),
        ], workingRunId: nil)
        XCTAssertEqual(blocks.map(\.id), ["ask", "work_r1_c1", "pic", "work_r1_c2", "end"])
    }

    func testMediaThatOnlyWorkSeparatesComeTogetherAfterIt() throws {
        let blocks = TimelineBlock.build([
            try item("ask", 1, ["type": "user_message", "text": "Show me"]),
            try command("c1", 2), try media("a", 3), try command("c2", 4), try media("b", 5),
            try item("end", 6, ["type": "assistant_message", "text": "Done"]),
        ], workingRunId: nil)
        XCTAssertEqual(blocks.map(\.id), ["ask", "work_r1_c1", "a", "b", "end"])
    }

    /// The simple mode hides the work of a turn that runs, not what the agent sends in it.
    func testAMediaShowsAtOnceWhenTheRunningWorkIsHidden() throws {
        let blocks = TimelineBlock.build([
            try item("ask", 1, ["type": "user_message", "text": "Show me"]),
            try command("c1", 2), try media("pic", 3), try command("c2", 4),
        ], workingRunId: "r1", runningWork: .hidden)
        XCTAssertEqual(blocks.map(\.id), ["ask", "pic"])
    }

    /// A row shows views only (`UIHostingConfiguration`) and the system player is a view controller: a
    /// representable of a controller stays empty there, with the sound of the video and no picture.
    @MainActor func testTheSystemPlayerShowsInsideARow() throws {
        let file = MediaFile(kind: .video, place: .url(URL(filePath: "/none.mp4")), filename: "none.mp4")
        let session = MediaVideoSession(file: file, card: "clip", from: 0, stage: .shared)
        let page = UIViewController(), window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = page
        window.isHidden = false
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        page.view.addSubview(scroll)
        defer { coordinator.teardown(); session.close(); window.isHidden = true }

        coordinator.apply(MobileTimelineRows(rows: [.block("clip", index: 0)], content: { _ in
            AnyView(MediaVideoSurface(session: session).frame(height: 220))
        }))
        settle(scroll)
        XCTAssertTrue(session.mounted)
        XCTAssertTrue(session.screen.parent === page)
        XCTAssertEqual(session.screen.view.frame.size, CGSize(width: 400, height: 220))

        coordinator.apply(MobileTimelineRows(rows: [.block("text", index: 0)], content: { _ in AnyView(Color.gray.frame(height: 40)) }))
        settle(scroll)
        XCTAssertNil(session.screen.parent)
    }

    @MainActor private func settle(_ scroll: UIScrollView) {
        for _ in 0..<10 {
            scroll.setNeedsLayout()
            scroll.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }
}
