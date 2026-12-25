#if os(macOS)
import AppKit
@testable import FondationKit
import SwiftUI
import Testing

/// The first text of an answer comes where the live line was (#23): the line has no height left in the frame that shows the
/// text, and the message above goes to its new place without passing it. The line folded under the text for a quarter of a
/// second, so the rows were too high by it.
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
    @MainActor struct Parts { let message = NSView(), text = NSView(), line = NSView() }

    /// The rows of the Mac timeline, with its spaces, for a chat shorter than its window.
    struct Chat: View {
        @ObservedObject var stage: Stage
        let parts: Parts

        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Probe(view: parts.message).frame(width: 200, height: 40)
                    if stage.page.items.contains(where: { $0.kind.type == "assistant_message" }) {
                        Color.clear.frame(height: 28)
                        Probe(view: parts.text).frame(width: 200, height: 20)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        LiveTurnRow(page: stage.page) { _ in Probe(view: parts.line).frame(width: 200, height: 28).padding(.bottom, 18) }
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

    private struct Look: Equatable { var message: CGFloat, text: Bool, line: Bool }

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
    private func looks(first: String = "msg_1", reduced: Bool = false, _ steps: [(seconds: Double, page: TimelinePage)]) async throws -> [[Look]] {
        let stage = Stage(Self.page(message: first)), parts = Parts()
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 500, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Chat(stage: stage, parts: parts).environment(\._accessibilityReduceMotion, reduced))
        window.orderBack(nil)
        defer { window.close() }
        /// A view with an opacity of 0 around it is not on screen.
        func shown(_ v: NSView) -> Bool {
            v.window != nil && sequence(first: v, next: \.superview).allSatisfy { $0.alphaValue > 0 && ($0.layer?.opacity ?? 1) > 0 }
        }
        func look() -> Look {
            Look(message: (700 - parts.message.convert(parts.message.bounds, to: nil).maxY).rounded(),
                 text: parts.text.window != nil, line: shown(parts.line))
        }
        // 700 less the lower padding, the space for the composer, the line with its space, a gap and the message.
        let start = Look(message: 700 - 16 - 90 - 46 - 18 - 40, text: false, line: true)
        let limit = ContinuousClock.now + .seconds(20)
        while look() != start, .now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(look() == start, "the chat is not at its place: \(look())")
        try await Task.sleep(for: .milliseconds(100))
        var all: [[Look]] = []
        for step in steps {
            stage.page = step.page
            var seen = [look()]
            let end = ContinuousClock.now + .seconds(step.seconds)
            while .now < end {
                try await Task.sleep(for: .milliseconds(2))
                if look() != seen.last { seen.append(look()) }
            }
            all.append(seen)
        }
        return all
    }

    /// The message with the line under it, then with the fold and the text in the place of the line.
    private static let before: CGFloat = 490, after: CGFloat = 452

    @Test(arguments: [true, false], ["msg_1", "local_1"]) func theMessageGoesToItsPlaceWithoutPassingIt(streaming: Bool, first: String) async throws {
        let seen = try await looks(first: first, [(1, Self.page([Self.text(streaming: streaming)]))])[0], places = seen.map(\.message)
        #expect(places.last == Self.after && places.allSatisfy { $0 >= Self.after && $0 <= Self.before }, "the message passes its place: \(places)")
        #expect(zip(places, places.dropFirst()).allSatisfy { $0 >= $1 }, "the message goes back: \(places)")
        #expect(seen.last == Look(message: Self.after, text: true, line: false), "\(seen)")
        if streaming { #expect(seen.allSatisfy { !($0.text && $0.line) }, "the line is still there under the text: \(seen)") }
    }

    @Test(arguments: [true, false]) func reduceMotionDoesTheSame(streaming: Bool) async throws {
        let seen = try await looks(reduced: true, [(1, Self.page([Self.text(streaming: streaming)]))])[0]
        #expect(Set(seen.map(\.message)).isSubset(of: [Self.before, Self.after]), "\(seen)")
        #expect(seen.last == Look(message: Self.after, text: true, line: false), "\(seen)")
    }

    private static let step = (id: "c", kind: ["type": "command_execution", "command": "ls"] as [String: Any])

    /// A text that comes whole, and its step right after it: the line never leaves the screen, and the rows only go up.
    @Test func theLineDoesNotBlinkBetweenATextAndItsStep() async throws {
        let text = Self.text(streaming: false)
        let seen = try await looks([(0.1, Self.page([text])), (1, Self.page([text, Self.step]))]).flatMap { $0 }, places = seen.map(\.message)
        #expect(seen.allSatisfy { $0.line }, "the line blinks: \(seen)")
        #expect(seen.last == Look(message: Self.after - 46, text: true, line: true), "\(seen)")
        #expect(zip(places, places.dropFirst()).allSatisfy { $0 >= $1 }, "the message goes back: \(places)")
    }

    /// A turn that starts and ends within a moment: its first page from the host holds the whole answer. "Setting up" faded
    /// out under the finished answer.
    @Test(arguments: ["msg_1", "local_1"]) func noLineLeavesUnderAnAnswerThatIsAlreadyFinished(first: String) async throws {
        let ended = Self.page(run: "idle", [Self.step, Self.text(streaming: false)])
        let seen = try await looks(first: first, [(0.1, Self.page(message: first, run: "starting")), (1, ended)])[1], places = seen.map(\.message)
        #expect(seen.allSatisfy { !($0.text && $0.line) }, "the line is still there under the answer: \(seen)")
        #expect(places.last == Self.after && zip(places, places.dropFirst()).allSatisfy { $0 >= $1 }, "the message passes its place: \(places)")
    }

    /// The end of the turn comes just after a whole text: the line goes, and no row moves for it.
    @Test func theEndRightAfterAWholeTextMovesNothing() async throws {
        let text = Self.text(streaming: false)
        let seen = try await looks([(0.1, Self.page([text])), (1, Self.page(run: "idle", [text]))])[1]
        #expect(seen.allSatisfy { $0.message == Self.after }, "a row moves: \(seen)")
        #expect(seen.last?.line == false, "\(seen)")
    }

    /// After a text that was written before the eyes of the reader, the next step brings the line back.
    @Test func theLineComesBackAfterAWrittenText() async throws {
        let pages = [(0.1, Self.page([Self.text(streaming: true)])), (1, Self.page([Self.text(streaming: false), Self.step]))]
        let seen = try await looks(pages).flatMap { $0 }, places = seen.map(\.message)
        #expect(seen.last == Look(message: Self.after - 46, text: true, line: true), "\(seen)")
        #expect(zip(places, places.dropFirst()).allSatisfy { $0 >= $1 }, "the message goes back: \(places)")
    }

    /// A finished text that nothing follows: the line comes back under it after its pause, and stays.
    @Test func theLineComesBackUnderATextThatNothingFollows() async throws {
        let seen = try await looks([(4, Self.page([Self.text(streaming: false)]))])[0]
        #expect(seen.last == Look(message: Self.after - 46, text: true, line: true), "\(seen)")
        #expect(seen.contains(Look(message: Self.after, text: true, line: false)), "\(seen)")
    }
}
#endif
