#if os(macOS)
import AppKit
@testable import FondationKit
import SwiftUI
import Testing

/// The page of the host joins under the first message of a new chat: the message goes up in one movement, not in one frame (#26).
@MainActor @Suite(.serialized) struct FirstAnswerRiseTests {
    final class Stage: ObservableObject {
        @Published var first = "local_1"
        @Published var answer: CGFloat = 0
        @Published var above: CGFloat = 0
        @Published var end: CGFloat = 90
    }
    struct Probe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    struct Chat: View {
        @ObservedObject var stage: Stage
        let spot: NSView

        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if stage.above > 0 { Color.clear.frame(height: stage.above) }
                    Probe(view: spot).frame(width: 200, height: 40)
                    if stage.answer > 0 { Color.clear.frame(height: stage.answer) }
                    Color.clear.frame(height: stage.end)
                }
                .risesWithFirstAnswer(firstRow: stage.first)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
        }
    }

    /// The place of the message, looked at every 2 ms for `seconds` after each step. `smooth`: no look finds it further than the
    /// movement can go in the time since the look before. On a loaded Mac that time can be long. `toTheEnd`: the last step lasts
    /// until its movement is over.
    private func looks(first: String = "local_1", reduced: Bool = false, smooth: Bool = false, toTheEnd: Bool = false, _ steps: [(seconds: Double, change: (Stage) -> Void)]) async throws -> [[CGFloat]] {
        try await show(first: first, reduced: reduced) { stage, _, top in
            var all: [[CGFloat]] = []
            for (i, step) in steps.enumerated() {
                let before = top(), waits = toTheEnd && i == steps.count - 1
                var last = ContinuousClock.now, movement = MovementEnd()
                step.change(stage)
                var seen = [top()]
                let end = ContinuousClock.now + .seconds(step.seconds)
                while .now < end || (waits && !movement.isOver(moved: seen.last != before)) {
                    try await Task.sleep(for: .milliseconds(2))
                    let now = ContinuousClock.now, gap = (now - last) / .milliseconds(1), place = top()
                    last = now
                    if smooth { #expect(seen.last! - place < 25 + gap, "from \(seen.last!) to \(place) in \(Int(gap)) ms") }
                    movement.looked(changed: place != seen.last)
                    if place != seen.last { seen.append(place) }
                }
                all.append(seen)
            }
            return all
        }
    }

    /// A short chat in a window, its message at rest. `onScreen`: behind the wallpaper, a scroll view takes wheel events only there.
    private func show<T>(first: String, reduced: Bool = false, onScreen: Bool = false,
                         _ body: @MainActor (Stage, NSView, @MainActor () -> CGFloat) async throws -> T) async throws -> T {
        let stage = Stage(), spot = NSView()
        stage.first = first
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 500, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if onScreen {
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
            window.setFrameOrigin(try #require(NSScreen.main).frame.origin)
        }
        window.contentView = NSHostingView(rootView: Chat(stage: stage, spot: spot).environment(\._accessibilityReduceMotion, reduced))
        window.orderBack(nil)
        defer { window.close() }
        func top() -> CGFloat { (700 - spot.convert(spot.bounds, to: nil).maxY).rounded() }
        let limit = ContinuousClock.now + .seconds(20)
        while spot.bounds.height != 40 || top() != 570, .now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(top() == 570, "the message is not at its place: \(top())")
        try await Task.sleep(for: .milliseconds(100))
        return try await body(stage, spot, top)
    }

    private func answers(_ height: CGFloat) -> (Stage) -> Void { { $0.first = "msg_1"; $0.answer = height } }

    /// Up only, never past the end, and in more than a few steps.
    private func isOneRise(_ seen: [CGFloat], from: CGFloat, to: CGFloat) -> Bool {
        seen.first == from && seen.last == to && zip(seen, seen.dropFirst()).allSatisfy { $0 > $1 } && seen.count > 5
    }

    @Test func theMessageRisesWithTheAnswer() async throws {
        let seen = try await looks(toTheEnd: true, [(0.8, answers(110))])[0]
        #expect(isOneRise(seen, from: 570, to: 460), "\(seen)")
    }

    @Test func anAnswerThatGrowsDuringTheRiseMakesNoStep() async throws {
        let seen = try await looks(smooth: true, toTheEnd: true, [(0.1, answers(110)), (0.8, { $0.answer = 170 })])
        #expect(isOneRise(seen[0] + seen[1].dropFirst(), from: 570, to: 400), "\(seen)")
    }

    @Test func theSpaceForTheComposerIsNoMovement() async throws {
        let seen = try await looks([(0.5, { $0.end = 140 })])[0]
        #expect(seen == [570, 520] || seen == [520], "\(seen)")
    }

    @Test func otherChatsAreNeverHeld() async throws {
        let opened = try await looks(first: "msg_1", [(0.5, { $0.answer = 110 })])[0]
        #expect(opened == [570, 460] || opened == [460], "\(opened)")
        let later = try await looks([(1.6, answers(110)), (0.5, { $0.answer = 150 }), (0.5, { $0.above = 60 })])
        #expect(later[1] == [460, 420] || later[1] == [420], "\(later[1])")
        #expect(later[2].count <= 2 && later[2].last == 420, "earlier rows join above: \(later[2])")
    }

    /// What the message does after `change`, in the middle of its movement of 0.3 s.
    private func onTheWay(_ change: (Stage, NSScrollView) throws -> Void) async throws -> [CGFloat] {
        try await show(first: "local_1", onScreen: true) { stage, spot, top in
            let scroll = try #require(spot.enclosingScrollView)
            answers(110)(stage)
            let limit = ContinuousClock.now + .seconds(5)
            while top() > 560, .now < limit { try await Task.sleep(for: .milliseconds(2)) }
            #expect(top() > 480, "nothing moves: \(top())")
            try change(stage, scroll)
            var seen = [top()]
            for _ in 0..<100 { try await Task.sleep(for: .milliseconds(4)); if top() != seen.last { seen.append(top()) } }
            return seen
        }
    }

    private func wheel(_ scroll: NSScrollView) throws {
        let step = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        scroll.scrollWheel(with: try #require(NSEvent(cgEvent: step)))
    }

    /// One step of the wheel, and the rows are where the scroll view has them.
    @Test(.enabled(if: NSScreen.main != nil)) func aWheelStepWinsAtOnce() async throws {
        let seen = try await onTheWay { _, scroll in try wheel(scroll) }
        #expect(seen.count <= 3 && seen.last == 460, "the movement goes on: \(seen)")
    }

    @Test(.enabled(if: NSScreen.main != nil)) func theScrollOfAnotherListChangesNothing() async throws {
        let other = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
        other.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 900))
        let seen = try await onTheWay { _, _ in NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: other) }
        #expect(seen.count > 5 && seen.last == 460, "the movement ended: \(seen)")
    }

    @Test(.enabled(if: NSScreen.main != nil)) func earlierTurnsThatJoinEndTheMovement() async throws {
        let seen = try await onTheWay { stage, _ in stage.first = "msg_0"; stage.above = 60 }
        #expect(seen.count <= 3 && seen.last == 460, "the movement goes on: \(seen)")
    }

    @Test func anAnswerTallerThanTheWindowIsNotHeld() async throws {
        let seen = try await looks([(0.5, answers(590))])[0]
        #expect(seen.count <= 3 && seen.last == -20, "\(seen)")
    }

    @Test func reduceMotionHasNoMovement() async throws {
        let seen = try await looks(reduced: true, [(0.5, answers(110))])[0]
        #expect(seen == [570, 460] || seen == [460], "\(seen)")
    }
}
#endif
