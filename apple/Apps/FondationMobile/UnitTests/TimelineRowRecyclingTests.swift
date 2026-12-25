@testable import FondationKit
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

    /// A row goes through another height and comes back within one frame, as a fold and an answer do when their
    /// turn is stopped and the next message leaves at once (#7). The first height was applied after the last one.
    func testAHeightThatIsAlreadyPastIsNotApplied() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }
        coordinator.apply(rows([("message", 40), ("fold", 28), ("answer", 90)]))
        settle(scroll)

        coordinator.reported(id: "fold", height: 4)
        coordinator.reported(id: "fold", height: 28)
        settle(scroll)
        XCTAssertEqual(heights(scroll), [40, 28, 90])
    }

    /// A turn is stopped, or ends, and the next message can leave at once (#7). The text of the answer comes from the
    /// stream until the page has it: between the two, a layout pass gave the row the height of its first words, and that
    /// height stayed. Played many times, with the page that comes at once, after a layout pass or a few frames later.
    func testNoRowIsDrawnOverTheNextOneWhenATurnEnds() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        let live = TimelineLiveStream.shared
        defer { coordinator.teardown(); live.retain(threads: []); window.isHidden = true }

        func item(_ id: String, _ ordinal: Int, updated: Int = 1, _ kind: [String: Any]) throws -> TurnItem {
            try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: [
                "id": id, "thread_id": "ends", "run_id": "r1", "ordinal": ordinal, "created_at_ms": 1, "updated_at_ms": updated, "kind": kind]))
        }
        let thread = try JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: [
            "id": "ends", "project_id": "p", "title": "Ends", "provider_instance_id": "claude", "runtime_mode": "auto",
            "interaction_mode": "default", "run_state": ["kind": "running"], "is_side_chat": false, "last_seq": 1,
            "pending_approvals": 0, "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1] as [String: Any]))
        let whole = (1...12).map { "Step \($0) done." }.joined(separator: " ")

        coordinator.apply(rows([("top", 1)]))
        settle(scroll)
        var wrong: [String] = []
        for round in 0..<24 {
            let ask = try item("ask\(round)", 1, ["type": "user_message", "text": "Write"])
            let step = try item("step\(round)", 2, ["type": "command_execution", "command": "ls", "exit_code": 0])
            func answer(_ text: String, _ updated: Int, streaming: Bool) throws -> TurnItem {
                try item("answer\(round)", 3, updated: updated, ["type": "assistant_message", "text": text, "streaming": streaming])
            }
            let next = try item("next\(round)", 4, ["type": "user_message", "text": "Stop, do this first"])
            func show(_ answer: TurnItem, running: Bool, next: TurnItem? = nil) {
                let items = [ask, step, answer] + (next.map { [$0] } ?? [])
                coordinator.apply(MobileTimelineRows(rows: items.enumerated().map {
                    .block($1.id, index: $0, lead: $0 == 1 ? WorkedForRow.touchLead : 0)
                }, content: { i in
                    let row = i == 1
                        ? AnyView(WorkedForRow(items: [step], durationMs: 900, running: running, render: { _ in AnyView(EmptyView()) }))
                        : AnyView(TurnItemRow(item: items[i], callbacks: TurnItemCallbacks()))
                    return AnyView(row.frame(width: 376, alignment: .leading).frame(maxWidth: .infinity)
                        .environment(\.timelineMobileActions, true).environment(\.timelineLatestAssistantId, answer.id))
                }, token: { MobileTimelineToken(items: [items[$0]], running: running) }))
            }
            // The page holds the first words, the stream the rest.
            let first = try answer("Step 1 done.", 1, streaming: true)
            let page = TimelinePage(thread: thread, items: [ask, step, first], hasEarlier: false, gapBeforeOrdinal: nil, totalItems: 3)
            show(first, running: true)
            frames(3)
            XCTAssertTrue(live.absorb(try answer(whole, 2, streaming: true), current: page))
            live.flush()
            frames(3)

            let last = try answer(whole, 3, streaming: false)
            XCTAssertFalse(live.absorb(last, current: page))
            switch round % 4 {
            case 0: break
            case 1: scroll.layoutIfNeeded()
            case 2: views(scroll).forEach { $0.setNeedsLayout() }; scroll.layoutIfNeeded(); CATransaction.flush()
            default: RunLoop.main.run(until: Date().addingTimeInterval(Double(round) / 1000))
            }
            show(last, running: false)
            if round % 8 >= 4 { show(last, running: false, next: next) }
            frames(5)

            let shown = views(scroll)
            for (i, row) in shown.enumerated() {
                let real = row.systemLayoutSizeFitting(CGSize(width: 400, height: UIView.layoutFittingCompressedSize.height),
                                                       withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
                if abs(row.frame.height - real) > 1.5 { wrong.append("round \(round), row \(i): \(row.frame.height) pt for \(real) pt") }
            }
            if shown.count != (round % 8 >= 4 ? 4 : 3) { wrong.append("round \(round): \(shown.count) rows") }
            coordinator.apply(MobileTimelineRows(rows: []))
        }
        XCTAssertEqual(wrong, [])
    }

    /// The first text of an answer comes where the live line was (#23). In the pass before the next frame the row of the line
    /// has no height left: with the height it had, the rows were too high for a frame, then came back.
    func testTheTextTakesThePlaceOfTheLiveLineInOneFrame() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }

        func list(_ page: TimelinePage) -> MobileTimelineRows {
            let line = LiveTurnRow(page: page, last: page.items.last, bar: 40) { _ in Color.gray.frame(height: 32) }
            return MobileTimelineRows(rows: page.items.enumerated().map { .block($1.id, index: $0) } + [.init(id: "b2-thinking", content: AnyView(line))],
                                      content: { i in AnyView(Color.gray.frame(height: i == 0 ? 40 : 60)) })
        }
        let ask: [String: Any] = ["type": "user_message", "text": "Hi"]
        for streaming in [true, false] {
            coordinator.apply(list(try page([ask])))
            settle(scroll)
            XCTAssertEqual(heights(scroll), [40, 32])

            coordinator.apply(list(try page([ask, ["type": "assistant_message", "text": "Step 1 done.", "streaming": streaming]])))
            scroll.layoutIfNeeded() // the pass that comes before the next frame, no report has landed yet
            XCTAssertEqual(heights(scroll), [40, 60, 1], "streaming: \(streaming)")
            settle(scroll)
            XCTAssertEqual(heights(scroll), [40, 60, 1], "streaming: \(streaming)")
            coordinator.apply(MobileTimelineRows(rows: []))
        }
    }

    /// A whole answer comes, a step after a moment, another answer, then the end of the turn (#23). The live line and the bar of
    /// the answer have one place: from the first text on, no row moves on screen, the bar shows only when the turn ends, and
    /// each of the two takes the touches there while it stands there.
    func testNoRowMovesBetweenTheFirstTextAndTheEndOfTheTurn() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }

        // As in the app: a long chat, the fold of what came before the answer, the last answer, the line. No row for the steps.
        func list(_ page: TimelinePage) -> MobileTimelineRows {
            let answer = page.items.last { $0.kind.type == "assistant_message" }, last = answer ?? page.items.last
            let working = page.thread.runState.isWorking ? page.thread.runState.runId : nil
            let bar = MobileTimelineLatest.assistantId(page, last: last)
            let line = LiveTurnRow(page: page, last: last, bar: ReadingMetrics.timelineGap + ReadingMetrics.answerBar.mobile / 2) { _ in Color.gray.frame(height: 32) }
            var rows: [MobileTimelineRowSpec] = [.block("earlier", index: 0), .block("ask", index: 1)]
            if let answer { rows += [.block("fold", index: 2), .block(answer.id, index: 3)] }
            rows.append(.init(id: "b2-thinking", lead: MobileThreadB2ThinkingRow.lead(last: last, page), content: AnyView(line)))
            return MobileTimelineRows(rows: rows, content: { i in
                guard i == 3, let answer else { return AnyView(Color.gray.frame(height: [1200, 40, 28][i])) }
                return AnyView(TurnItemRow(item: answer, callbacks: TurnItemCallbacks()).frame(width: 376, alignment: .leading).frame(maxWidth: .infinity)
                    .environment(\.timelineMobileActions, true).environment(\.timelineLatestAssistantId, bar).environment(\.timelineWorkingRunId, working))
            }, token: { i in i == 3 ? MobileTimelineToken(items: [answer].compactMap { $0 }, running: working != nil, latest: bar == answer?.id) : MobileTimelineToken() })
        }
        /// Where the message and the upper edge of the answer are on screen, at each frame.
        func watch(_ seconds: Double, _ page: TimelinePage) -> [[CGFloat]] {
            coordinator.apply(list(page))
            var seen: [[CGFloat]] = []
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.004))
                scroll.layoutIfNeeded() // as before each frame: this window has no screen that asks for it
                let place = views(scroll).filter { $0.frame.height < 1000 }.prefix(3).map { ($0.frame.maxY - scroll.contentOffset.y).rounded() }
                if place != seen.last { seen.append(place) }
            }
            return seen
        }
        let ask: [String: Any] = ["type": "user_message", "text": "Hi"], step: [String: Any] = ["type": "command_execution", "command": "ls"]
        func text(_ words: String) -> [String: Any] { ["type": "assistant_message", "text": words, "streaming": false] }
        let first = text("First I look at the files."), second = text("Now I check the tests.")

        for (gap, pause) in [(0.12, "short"), (0.8, "long")] {
            coordinator.apply(MobileTimelineRows(rows: []))
            coordinator.apply(list(try page([ask])))
            settle(scroll)
            let came = watch(gap, try page([ask, first])), rest = came.last
            guard rest?.count == 3 else { return XCTFail("not the message, the fold and the answer: \(came)") }
            var after = [watch(0.6, try page([ask, first, step]))]
            let working = views(scroll), slot = CGPoint(x: 60, y: working.dropLast().last!.frame.maxY - 16)
            let touched = scroll.hitTest(slot, with: nil)
            XCTAssertTrue(touched?.isDescendant(of: working.last!) == true,
                          "the line is not touched in its place: row \(working.firstIndex { touched?.isDescendant(of: $0) == true } ?? -1) of \(working.map(\.frame))")
            after.append(watch(gap, try page([ask, first, step, second])))
            after.append(watch(0.6, try page([ask, first, step, second, step])))
            after.append(watch(0.6, try page([ask, first, step, second, step], run: "idle")))
            XCTAssertTrue(after.joined().allSatisfy { $0 == rest }, "\(pause) pause, a row moves: \(came) then \(after)")
            let ended = views(scroll), button = CGPoint(x: 20, y: ended.dropLast().last!.frame.maxY - 16)
            XCTAssertTrue(scroll.hitTest(button, with: nil)?.isDescendant(of: ended.dropLast().last!) == true, "the bar is not touched")
        }
    }

    private func page(_ kinds: [[String: Any]], run: String = "running") throws -> TimelinePage {
        let state: [String: Any] = run == "idle" ? ["kind": run] : ["kind": run, "run_id": "r1", "started_at_ms": 1]
        let thread = try JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: [
            "id": "line", "project_id": "p", "title": "Line", "provider_instance_id": "claude", "runtime_mode": "auto",
            "interaction_mode": "default", "run_state": state, "is_side_chat": false,
            "last_seq": 1, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1] as [String: Any]))
        let items = try kinds.enumerated().map { i, kind in
            try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: [
                "id": "i\(i)", "thread_id": "line", "run_id": "r1", "ordinal": i + 1, "created_at_ms": 1, "updated_at_ms": 1, "kind": kind]))
        }
        return TimelinePage(thread: thread, items: items, hasEarlier: false, gapBeforeOrdinal: nil, totalItems: UInt64(items.count))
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

    /// A few frames, as the app draws them: no layout pass of the test's own.
    private func frames(_ count: Int) {
        for _ in 0..<count { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// Heights of the rows on screen, from top to bottom (the scroll indicators are not rows).
    private func heights(_ scroll: UIScrollView) -> [CGFloat] {
        views(scroll).map(\.frame.height)
    }

    private func views(_ scroll: UIScrollView) -> [UIView] {
        scroll.subviews.filter { $0 is UIContentView }.sorted { $0.frame.minY < $1.frame.minY }
    }
}
