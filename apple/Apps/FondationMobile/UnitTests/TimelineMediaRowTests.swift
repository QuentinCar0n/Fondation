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

    /// The simple mode hides the work that runs, not what the agent sends. The work before a picture is over:
    /// its closed fold comes with the picture, so none joins above it when the turn ends (#23).
    func testAMediaShowsAtOnceWhenTheRunningWorkIsHidden() throws {
        let blocks = TimelineBlock.build([
            try item("ask", 1, ["type": "user_message", "text": "Show me"]),
            try command("c1", 2), try media("pic", 3), try command("c2", 4),
        ], workingRunId: "r1", runningWork: .hidden)
        XCTAssertEqual(blocks.map(\.id), ["ask", "work_r1_c1", "pic"])
    }

    /// The end of a turn moves nothing (#23): the answer keeps the same rows above it.
    func testTheRowsAboveTheAnswerStayWhenTheTurnEnds() throws {
        let ask = try item("ask", 1, ["type": "user_message", "text": "Go"])
        let end = try item("cp", 9, ["type": "checkpoint", "checkpoint_id": "cp", "git_ref": "none", "added": 0, "removed": 0])
        func answer(_ streaming: Bool) throws -> TurnItem {
            try item("a", 3, ["type": "assistant_message", "text": "Done", "streaming": streaming])
        }
        let c1 = try command("c1", 2)
        for mode in [TimelineRunningWork.hidden, .steps, .fold] {
            let worked = TimelineBlock.build([ask, c1, try answer(true)], workingRunId: "r1", runningWork: mode)
            XCTAssertEqual(worked.map(\.id), ["ask", "work_r1_c1", "a"])
            XCTAssertEqual(TimelineBlock.build([ask, c1, try answer(false), end], workingRunId: nil).map(\.id), worked.map(\.id))
            // No step: the empty fold becomes "Worked for", at the same place.
            let plain = TimelineBlock.build([ask, try answer(true)], workingRunId: "r1", runningWork: mode)
            XCTAssertEqual(plain.map(\.id), ["ask", "work_r1_", "a"])
            XCTAssertEqual(TimelineBlock.build([ask, try answer(false), end], workingRunId: nil).map(\.id), plain.map(\.id))
            // The turn is over and its checkpoint is a frame behind: the place stays. A chat opened later has no such place.
            XCTAssertEqual(TimelineBlock.build([ask, try answer(false)], workingRunId: nil, endedRunId: "r1").map(\.id), plain.map(\.id))
            XCTAssertEqual(TimelineBlock.build([ask, try answer(false)], workingRunId: nil).map(\.id), ["ask", "a"])
        }
    }

    /// The same end in the chat itself: with no step before the answer, no row moves and none is drawn over the next.
    @MainActor func testAPlainAnswerDoesNotMoveWhenItsTurnEnds() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }
        func rows() -> [CGRect] {
            scroll.subviews.filter { $0 is UIContentView && !$0.isHidden }.map(\.frame).sorted { $0.maxY < $1.maxY }
        }
        func show(_ items: [TurnItem], working: String?) {
            let blocks = TimelineBlock.build(items, workingRunId: working, runningWork: .hidden, endedRunId: working == nil ? "r1" : nil)
            coordinator.apply(MobileTimelineRows(rows: blocks.enumerated().map { i, block in
                if case .work = block { return .block(block.id, index: i, lead: WorkedForRow.touchLead) }
                return .block(block.id, index: i)
            }, content: { i in
                switch blocks[i] {
                case .item(let item): AnyView(TurnItemRow(item: item, callbacks: TurnItemCallbacks()).frame(width: 376, alignment: .leading))
                case .work(_, let items, let ms, let running):
                    AnyView(WorkedForRow(items: items, durationMs: ms, running: running, render: { _ in AnyView(EmptyView()) }).frame(width: 376))
                default: AnyView(EmptyView())
                }
            }, token: { i in
                switch blocks[i] {
                case .item(let item): MobileTimelineToken(items: [item])
                case .work(_, let items, _, let running): MobileTimelineToken(items: items, running: running)
                default: MobileTimelineToken()
                }
            }))
            settle(scroll)
        }
        let text = (1...12).map { "Step \($0) done." }.joined(separator: " ")
        let ask = try item("ask", 1, ["type": "user_message", "text": "Go"])
        let end = try item("cp", 9, ["type": "checkpoint", "checkpoint_id": "cp", "git_ref": "none", "added": 0, "removed": 0])
        show([ask, try item("a", 3, ["type": "assistant_message", "text": text, "streaming": true])], working: "r1")
        let before = rows()
        XCTAssertEqual(before.count, 3)
        let answer = try item("a", 3, ["type": "assistant_message", "text": text, "streaming": false])
        show([ask, answer], working: nil)
        XCTAssertEqual(rows().map(\.minY), before.map(\.minY))
        show([ask, answer, end], working: nil)
        let after = rows()
        XCTAssertEqual(after.count, 3)
        XCTAssertEqual(after.map(\.minY), before.map(\.minY))
        for (row, next) in zip(after, after.dropFirst()) {
            XCTAssertLessThanOrEqual(row.maxY, next.minY + 0.5)
        }
    }

    /// An answer gets a new line, and its row grows a frame later: the lines already there do not move meanwhile.
    @MainActor func testTheTextStaysWhileItsRowWaitsToGrow() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }
        let lines = GrowingLines(), first = UIView()
        coordinator.apply(MobileTimelineRows(rows: [.block("answer", index: 0)], content: { _ in
            AnyView(GrowingAnswer(lines: lines, first: first))
        }))
        settle(scroll)
        let row = try XCTUnwrap(scroll.subviews.first { $0 is UIContentView })
        let before = first.convert(first.bounds, to: scroll).minY
        XCTAssertEqual(row.frame.height, 40)

        lines.more = 60
        row.setNeedsLayout()
        row.layoutIfNeeded()
        XCTAssertEqual(row.frame.height, 40, "the row grows at the next frame, not in this pass")
        XCTAssertEqual(first.convert(first.bounds, to: scroll).minY, before, accuracy: 0.5)
        settle(scroll)
        XCTAssertEqual(row.frame.height, 100)
        XCTAssertEqual(first.convert(first.bounds, to: scroll).minY, before, accuracy: 0.5)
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

@Observable private final class GrowingLines { var more: CGFloat = 0 }

/// A first line that a test can find, and more lines under it.
private struct GrowingAnswer: View {
    let lines: GrowingLines
    let first: UIView

    var body: some View {
        VStack(spacing: 0) {
            Line(view: first).frame(height: 40)
            Color.gray.frame(height: lines.more)
        }
    }

    private struct Line: UIViewRepresentable {
        let view: UIView
        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ view: UIView, context: Context) {}
    }
}
