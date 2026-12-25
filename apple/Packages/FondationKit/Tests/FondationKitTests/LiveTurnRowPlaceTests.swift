#if os(macOS)
import AppKit
@testable import FondationKit
import SwiftUI
import Testing

/// The live line and the action bar of an answer have one place (#23). The first text comes where the line was, and the
/// message above goes to its new place without passing it. From there no row moves until something joins the chat: not for a
/// step, not for a pause, not for the end of the turn. The line itself never leaves its place.
@MainActor @Suite(.serialized) struct LiveTurnRowPlaceTests {
    final class Stage: ObservableObject {
        @Published var page: TimelinePage
        init(_ page: TimelinePage) { self.page = page }
    }
    struct Probe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
    @MainActor struct Parts { let message = NSView(), text = NSView(), bar = NSView(), line = NSView() }

    /// The rows of the Mac timeline, with its spaces, for a chat shorter than its window. As there, the last answer stands under
    /// the fold of what came before it, and a step after it has a row only when the steps are shown.
    struct Chat: View {
        @ObservedObject var stage: Stage
        let parts: Parts
        let showsSteps: Bool

        private var answer: TurnItem? { stage.page.items.last { $0.kind.type == "assistant_message" } }
        private var last: TurnItem? { showsSteps ? stage.page.items.last : answer ?? stage.page.items.last }

        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Probe(view: parts.message).frame(width: 200, height: 40)
                    if answer != nil {
                        Color.clear.frame(height: 28)
                        VStack(spacing: 8) {
                            Probe(view: parts.text).frame(width: 200, height: 20)
                            // Its action bar, or the place of it.
                            Color.clear.frame(width: 200, height: 20).overlay { if !stage.page.thread.runState.isWorking { Probe(view: parts.bar) } }
                        }
                    }
                    if let last, last.id != answer?.id, last.kind.type != "user_message" { Color.clear.frame(height: 20) }
                    VStack(alignment: .leading, spacing: 0) {
                        LiveTurnRow(page: stage.page, last: last, bar: 18 + 10, insets: EdgeInsets(top: 0, leading: 0, bottom: 18, trailing: 0)) { _ in
                            Probe(view: parts.line).frame(width: 200, height: 28).padding(.vertical, -4)
                        }
                        Color.clear.frame(height: 90)
                    }
                }
                .padding(.vertical, 16).risesWithFirstAnswer(firstRow: stage.page.items.first?.id)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
        }
    }

    /// `line`: how far its middle is from the lower edge of the window. Nil: it is not on screen.
    private struct Look: Equatable { var message: CGFloat, text: Bool, line: CGFloat?, bar = false }

    static func page(message: String = "msg_1", run: String = "running", _ more: [(id: String, kind: [String: Any])] = []) -> TimelinePage {
        let all = [(id: message, kind: ["type": "user_message", "text": "Hi"] as [String: Any])] + more
        let items = all.enumerated().map { ThreadStatusLineTests.item($1.id, ordinal: UInt64($0 + 1), $1.kind) }
        let state: [String: Any] = run == "idle" ? ["kind": run] : ["kind": run, "run_id": "r1", "started_at_ms": 1]
        return TimelinePage(thread: ThreadStatusLineTests.thread(run: state),
                            items: items, hasEarlier: false, gapBeforeOrdinal: nil, totalItems: UInt64(items.count))
    }

    static func text(streaming: Bool) -> (id: String, kind: [String: Any]) {
        ("a", ["type": "assistant_message", "text": "Step 1 done.", "streaming": streaming])
    }

    /// What is on screen after each page, looked at every 2 ms: only the looks that differ from the one before.
    /// `toTheEnd`: the last page stays until the movement of the message is over.
    private func looks(first: String = "msg_1", reduced: Bool = false, showsSteps: Bool = false, moving: Bool = false, toTheEnd: Bool = false, _ steps: [(seconds: Double, page: TimelinePage)]) async throws -> [[Look]] {
        let stage = Stage(Self.page(message: first)), parts = Parts()
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 500, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Chat(stage: stage, parts: parts, showsSteps: showsSteps).environment(\._accessibilityReduceMotion, reduced))
        window.orderBack(nil)
        defer { window.close() }
        /// A view with an opacity of 0 around it is not on screen.
        func shown(_ v: NSView) -> Bool {
            v.window != nil && sequence(first: v, next: \.superview).allSatisfy { $0.alphaValue > 0 && ($0.layer?.opacity ?? 1) > 0 }
        }
        func look() -> Look {
            Look(message: (700 - parts.message.convert(parts.message.bounds, to: nil).maxY).rounded(),
                 text: parts.text.window != nil,
                 line: shown(parts.line) ? parts.line.convert(parts.line.bounds, to: nil).midY.rounded() : nil, bar: parts.bar.window != nil)
        }
        // 700 less the lower padding, the space for the composer, the line with its space, a gap and the message.
        let start = Look(message: Self.before, text: false, line: Self.place)
        let limit = ContinuousClock.now + .seconds(20)
        while look() != start, .now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(look() == start, "the chat is not at its place: \(look())")
        try await Task.sleep(for: .milliseconds(100))
        var all: [[Look]] = []
        for (i, step) in steps.enumerated() {
            let before = look().message, waits = toTheEnd && i == steps.count - 1, began = ContinuousClock.now
            withAnimation(moving ? .easeOut(duration: 0.3) : nil) { stage.page = step.page }
            var seen = [look()]
            let end = ContinuousClock.now + .seconds(step.seconds)
            var movement = MovementEnd()
            while .now < end || (waits && !movement.isOver(moved: seen.last?.message != before)) {
                try await Task.sleep(for: .milliseconds(2))
                var now = look()
                // After its pause the line may come back: from then on only the message is read.
                if waits, seen.last?.line == nil, .now - began >= AgentThinkingIndicator.pause { now.line = nil }
                movement.looked(changed: now != seen.last)
                if now != seen.last { seen.append(now) }
            }
            all.append(seen)
        }
        return all
    }

    /// The message with the line under it, then with the fold, the text and the place of its bar under it.
    private static let before: CGFloat = 498, after: CGFloat = 424
    /// The middle of the line and of the bar, from the lower edge of the window: the lower padding, the space for the composer,
    /// a gap, half a bar.
    private static let place: CGFloat = 16 + 90 + 18 + 10

    @Test(arguments: [true, false], ["msg_1", "local_1"]) func theMessageGoesToItsPlaceWithoutPassingIt(streaming: Bool, first: String) async throws {
        let seen = try await looks(first: first, toTheEnd: true, [(1, Self.page([Self.text(streaming: streaming)]))])[0], places = seen.map(\.message)
        #expect(places.last == Self.after && places.allSatisfy { $0 >= Self.after && $0 <= Self.before }, "the message passes its place: \(places)")
        #expect(zip(places, places.dropFirst()).allSatisfy { $0 >= $1 }, "the message goes back: \(places)")
        #expect(seen.last == Look(message: Self.after, text: true, line: nil), "\(seen)")
        if streaming { #expect(seen.allSatisfy { !$0.text || $0.line == nil }, "the line is still there under the text: \(seen)") }
    }

    @Test(arguments: [true, false]) func reduceMotionDoesTheSame(streaming: Bool) async throws {
        let text = Self.text(streaming: streaming)
        let seen = try await looks(reduced: true, [(1, Self.page([text])), (0.5, Self.page([text, Self.step])), (0.5, Self.page(run: "idle", [text, Self.step]))])
        #expect(Set(seen[0].map(\.message)).isSubset(of: [Self.before, Self.after]), "\(seen)")
        #expect(seen[0].last == Look(message: Self.after, text: true, line: nil), "\(seen)")
        #expect((seen[1] + seen[2]).allSatisfy { $0.message == Self.after && [nil, Self.place].contains($0.line) }, "\(seen)")
        #expect(seen[1].last?.line == Self.place && seen[2].last?.line == nil, "\(seen)")
    }

    private static let step = (id: "c", kind: ["type": "command_execution", "command": "ls"] as [String: Any])

    /// A text that comes whole, and its step right after it: the line never leaves the screen nor its place, and no row moves.
    @Test func aStepRightAfterATextChangesOnlyWords() async throws {
        let text = Self.text(streaming: false)
        let seen = try await looks([(0.12, Self.page([text])), (1, Self.page([text, Self.step]))])
        #expect(seen.flatMap { $0 }.allSatisfy { $0.line == Self.place }, "the line blinks or moves: \(seen)")
        #expect(seen[1].allSatisfy { $0.message == Self.after }, "a row moves for the step: \(seen)")
    }

    /// The step takes longer to come: the line may fade, in its place. The rows stay.
    @Test func aStepAWhileAfterATextMovesNothing() async throws {
        let text = Self.text(streaming: false), next = (id: "b", kind: Self.text(streaming: false).kind)
        let seen = try await looks([(0.8, Self.page([text])), (0.8, Self.page([text, Self.step])), (0.8, Self.page([text, Self.step, next])),
                                    (0.8, Self.page([text, Self.step, next, (id: "d", kind: Self.step.kind)]))])
        #expect(seen.dropFirst().joined().allSatisfy { $0.message == Self.after }, "a row moves: \(seen)")
        #expect(seen.joined().allSatisfy { $0.line == nil || $0.line == Self.place }, "the line leaves its place: \(seen)")
        #expect(seen[1].last?.line == Self.place && seen[3].last?.line == Self.place, "\(seen)")
    }

    /// A turn that starts and ends within a moment: its first page from the host holds the whole answer, often with the
    /// checkpoint that the host saves after it and that has no row of its own. "Setting up" faded out under the finished answer.
    @Test(arguments: ["msg_1", "local_1"], [false, true]) func noLineLeavesUnderAnAnswerThatIsAlreadyFinished(first: String, checkpoint: Bool) async throws {
        let saved = (id: "k", kind: ["type": "checkpoint", "git_ref": "none"] as [String: Any])
        let ended = Self.page(run: "idle", [Self.step, Self.text(streaming: false)] + (checkpoint ? [saved] : []))
        let seen = try await looks(first: first, toTheEnd: true, [(0.1, Self.page(message: first, run: "starting")), (1, ended)])[1], places = seen.map(\.message)
        #expect(seen.allSatisfy { !$0.text || $0.line == nil }, "the line is still there under the answer: \(seen)")
        #expect(places.last == Self.after && zip(places, places.dropFirst()).allSatisfy { $0 >= $1 }, "the message passes its place: \(places)")
    }

    /// The turn ends while the composer goes down after a first message: that change is part of a movement, and a view that leaves
    /// in a movement fades by itself. The line stood in the place of the bar, so it would fade over the bar.
    @Test func theBarTakesThePlaceWithoutAFadeWhileTheComposerMoves() async throws {
        let text = Self.text(streaming: false)
        let seen = try await looks(moving: true, [(0.12, Self.page([text])), (1, Self.page(run: "idle", [text]))])[1]
        #expect(seen.allSatisfy { !$0.bar || $0.line == nil }, "the line is still there over the bar: \(seen)")
        #expect(seen.last == Look(message: Self.after, text: true, line: nil, bar: true), "\(seen)")
    }

    /// The end of the turn just after a whole text, while a step runs, and under a line that came back: the line goes in the
    /// frame that shows the bar, and no row moves.
    @Test(arguments: [0.1, 0.8, 3]) func theEndOfTheTurnMovesNothing(seconds: Double) async throws {
        let text = Self.text(streaming: false), step = seconds == 0.8 ? [Self.step] : []
        let seen = try await looks([(1, Self.page([Self.text(streaming: true)])), (seconds, Self.page([text] + step)), (1, Self.page(run: "idle", [text] + step))])
        #expect(seen.dropFirst().joined().allSatisfy { $0.message == Self.after }, "a row moves: \(seen)")
        #expect(seen[2].allSatisfy { !$0.bar || $0.line == nil }, "the line is still there over the bar: \(seen)")
        #expect(seen[2].last == Look(message: Self.after, text: true, line: nil, bar: true), "\(seen)")
    }

    /// Steps that are shown have a row under the answer: the line comes back under them.
    @Test func aStepThatIsShownTakesTheLineUnderIt() async throws {
        let pages = [(0.1, Self.page([Self.text(streaming: true)])), (1, Self.page([Self.text(streaming: false), Self.step]))]
        let seen = try await looks(showsSteps: true, pages).flatMap { $0 }, places = seen.map(\.message)
        #expect(seen.last == Look(message: Self.after - 20 - 18 - 38, text: true, line: Self.place), "\(seen)")
        #expect(zip(places, places.dropFirst()).allSatisfy { $0 >= $1 }, "the message goes back: \(places)")
    }

    /// A finished text that nothing follows: the line comes back under it after its pause, and stays.
    @Test func theLineComesBackUnderATextThatNothingFollows() async throws {
        let seen = try await looks([(4, Self.page([Self.text(streaming: false)]))])[0]
        #expect(seen.last == Look(message: Self.after, text: true, line: Self.place), "\(seen)")
        #expect(seen.contains(Look(message: Self.after, text: true, line: nil)), "\(seen)")
    }

    /// The real rows: an answer is as tall while its turn runs as with its bar, and the line as tall as the bar, at every text size.
    @Test(arguments: [16, 20] as [CGFloat]) func theLineAndTheBarHaveOneHeight(textSize: CGFloat) {
        var fonts = AppFonts()
        fonts.textSize = textSize
        func height(_ row: some View) -> CGFloat {
            NSHostingView(rootView: row.appTextSize(fonts).frame(width: 400, alignment: .leading)).fittingSize.height
        }
        let page = Self.page([Self.text(streaming: false)]), answer = page.items[1]
        func row(running: Bool) -> CGFloat {
            height(TurnItemRow(item: answer, callbacks: TurnItemCallbacks()).environment(\.timelineWorkingRunId, running ? "r1" : nil)
                .environment(\.timelineLatestAssistantId, running ? nil : answer.id))
        }
        let text = height(MarkdownView("Step 1 done.", fontSize: (ReadingMetrics.macMessage * textSize / 16).rounded(), onOpenFile: nil))
        #expect(row(running: true) == row(running: false))
        #expect(row(running: false) - text - ReadingMetrics.replyActionsGap.mac == ReadingMetrics.answerBar.mac)
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        #expect(height(ThreadLiveRow(store: store, page: Self.page(), last: page.items[0], gap: 18)) == ReadingMetrics.answerBar.mac)
    }
}
#endif
