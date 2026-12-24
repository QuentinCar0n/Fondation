import FondationKit
import SwiftUI
import XCTest
@testable import FondationMobile

/// Heights of the timeline rows when the view of a row that left serves a row that arrives.
@MainActor
final class TimelineRowRecyclingTests: XCTestCase {
    /// The plan card carried under the last message goes back to its own turn when the turn ends: one row
    /// leaves and another of the same height arrives in the same update. The new row kept an estimated
    /// height, and the open card was drawn over the reply.
    func testARowThatTakesTheViewOfARowOfTheSameHeightGetsItsOwnHeight() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }

        coordinator.apply(rows([("question", 40), ("reply", 90), ("message", 40), ("plan_carried", 194)]))
        settle(scroll)
        XCTAssertEqual(heights(scroll), [40, 90, 40, 194])

        coordinator.apply(rows([("question", 40), ("plan", 194), ("reply", 90), ("message", 40)]))
        settle(scroll)
        XCTAssertEqual(heights(scroll), [40, 194, 90, 40])
    }

    /// The host's row takes the place of the message shown at the send (#26). Drawn once at an estimated
    /// height, its text sat 17 pt too high for a few frames. The first layout pass must have the real height.
    func testARowThatReplacesAnotherIsMeasuredBeforeItIsDrawn() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }

        coordinator.apply(rows([("top", 1), ("local_message", 68)]))
        settle(scroll)
        XCTAssertEqual(heights(scroll), [1, 68])

        coordinator.apply(rows([("top", 1), ("message", 68)]))
        scroll.layoutIfNeeded() // the pass that comes before the next frame, no report has landed yet
        XCTAssertEqual(heights(scroll), [1, 68])
    }

    /// The header of a fold is 28 pt high and is touched over 44 pt (#7). The rest is the empty space above its row:
    /// the message before it and the answer under it keep every touch of their own, up to their edges.
    func testTheHeaderOfAFoldIsTouchedInTheSpaceAboveItsRow() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }
        let lead = WorkedForRow.touchLead
        XCTAssertLessThanOrEqual(lead, ReadingMetrics.timelineGap)

        let step = try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": "c1", "thread_id": "t", "run_id": "r1", "ordinal": 1, "created_at_ms": 0, "updated_at_ms": 0,
            "kind": ["type": "command_execution", "command": "ls", "exit_code": 0],
        ]))
        func list(lead: CGFloat) -> MobileTimelineRows {
            MobileTimelineRows(rows: [.block("message", index: 0), .block("fold", index: 1, lead: lead), .block("answer", index: 2)], content: { i in
                i == 1 ? AnyView(WorkedForRow(items: [step], durationMs: 900, running: false, render: { _ in AnyView(EmptyView()) }))
                    : AnyView(Color.gray.frame(height: 60))
            })
        }
        coordinator.apply(list(lead: 0))
        settle(scroll)
        let plain = views(scroll).map(\.frame)
        coordinator.apply(MobileTimelineRows(rows: []))
        coordinator.apply(list(lead: lead))
        settle(scroll)
        let shown = views(scroll)
        XCTAssertEqual(shown.count, 3)
        // Nothing moved: the same rows at the same place.
        XCTAssertEqual(shown[0].frame, plain[0])
        XCTAssertEqual(shown[2].frame, plain[2])
        XCTAssertEqual(shown[1].frame.maxY, plain[1].maxY)
        XCTAssertEqual(shown[1].frame.height, plain[1].height + lead)
        XCTAssertGreaterThanOrEqual(shown[1].frame.height, 44)
        // Both edges of the target, and the first points past them.
        func row(at y: CGFloat) -> Int? {
            guard let hit = scroll.hitTest(CGPoint(x: 100, y: y), with: nil) else { return nil }
            return shown.firstIndex { hit.isDescendant(of: $0) }
        }
        XCTAssertEqual(row(at: shown[1].frame.minY + 1), 1)
        XCTAssertEqual(row(at: shown[1].frame.maxY - 1), 1)
        XCTAssertEqual(row(at: shown[0].frame.maxY - 1), 0)
        XCTAssertNil(row(at: shown[0].frame.maxY + 1))
        XCTAssertEqual(row(at: shown[2].frame.minY + 1), 2)
    }

    private func rows(_ list: [(id: String, height: CGFloat)]) -> MobileTimelineRows {
        MobileTimelineRows(rows: list.enumerated().map { .block($1.id, index: $0) },
                           content: { i in AnyView(Color.gray.frame(height: list[i].height)) })
    }

    /// Layout passes, then the height reports of the rows, which land on a later frame.
    private func settle(_ scroll: UIScrollView) {
        for _ in 0..<10 {
            scroll.setNeedsLayout()
            scroll.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    /// Heights of the rows on screen, from top to bottom (the scroll indicators are not rows).
    private func heights(_ scroll: UIScrollView) -> [CGFloat] {
        views(scroll).map(\.frame.height)
    }

    private func views(_ scroll: UIScrollView) -> [UIView] {
        scroll.subviews.filter { $0 is UIContentView }.sorted { $0.frame.minY < $1.frame.minY }
    }
}
