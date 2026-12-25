#if os(macOS)
import AppKit
@testable import FondationKit
import SwiftUI
import Testing

/// The first message of a new chat leaves from the composer of the home and goes down with it. With Reduce Motion the composer,
/// the message and the greeting never slide (#26).
@MainActor @Suite(.serialized) struct HomeChatMotionTests {
    final class Stage: ObservableObject {
        @Published var home = true
        /// The page of the host: the message has its id, and the answer stands under it.
        @Published var answered = false
        /// How long the space for the composer takes to come in, on a Mac with work to do.
        var late = 0
    }
    struct Probe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
    @MainActor struct Parts { let greeting = NSView(), composer = NSView(), footer = NSView(), message = NSView() }

    /// The stage of the Mac window (`conversationStage`), with the same curves, places and modifiers.
    struct Screen: View {
        @ObservedObject var stage: Stage
        let parts: Parts, messageId: String, reduced: Bool
        @State private var inset: CGFloat = 0

        var body: some View {
            let home = stage.home
            ZStack(alignment: .top) {
                ZStack {
                    if !home { conversation.transition(HomeChatMotion.part(reduced)) }
                }
                .animation(HomeChatMotion.conversation(reduced), value: home)
                column(home).animation(HomeChatMotion.column(reduced), value: home)
            }
        }

        private var conversation: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    let id = stage.answered ? "msg_1" : messageId
                    Probe(view: parts.message).frame(width: 200, height: 40).firstMessageFlight(id).id(id)
                    if stage.answered { Color.clear.frame(height: 92) }
                    ComposerInsetMotion(inset) { Color.clear.frame(height: max(1, $0 + 12)) }
                }
                .padding(.vertical, 16).risesWithFirstAnswer(firstRow: stage.answered ? "msg_1" : messageId)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
        }

        private func column(_ home: Bool) -> some View {
            VStack(spacing: 0) {
                if home { Probe(view: parts.greeting).frame(width: 300, height: 84).transition(HomeChatMotion.part(reduced)) }
                Probe(view: parts.composer).frame(width: 300, height: 60).firstMessageComposer()
                if home { Probe(view: parts.footer).frame(width: 300, height: 32).transition(HomeChatMotion.part(reduced)) }
            }
            .padding(.bottom, home ? 0 : 20)
            .composerInset(Binding { inset } set: { height in
                Task { try? await Task.sleep(for: .milliseconds(stage.late)); inset = height }
            }, draft: home ? nil : "A", files: { 0 })
            .animation(reduced ? nil : FMotion.travel) { $0.offset(y: home ? -250 : 0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private struct Seen { var greeting: CGFloat?, composer: CGFloat?, footer: CGFloat?, message: CGFloat?, shown = true }

    /// Where each part stands, one look per frame of 60 per second: on the home, then for one second after the send.
    /// `answer`: the page of the host comes when the message has left the composer of the home.
    private func looks(reduced: Bool, answer: Bool = false, late: Int = 0) async throws -> [Seen] {
        let stage = Stage(), parts = Parts(), run = "run_\(UUID().uuidString)"
        let screen = Screen(stage: stage, parts: parts, messageId: FondationStoreViewModel.localMessageId(run), reduced: reduced)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 500, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: screen.environment(\._accessibilityReduceMotion, reduced))
        window.orderBack(nil)
        defer { window.close() }
        func top(_ v: NSView) -> CGFloat? { v.window == nil ? nil : 700 - v.convert(v.bounds, to: nil).maxY }
        /// A view with an opacity of 0 around it is not on screen.
        func shown(_ v: NSView) -> Bool { sequence(first: v, next: \.superview).allSatisfy { $0.alphaValue > 0 && ($0.layer?.opacity ?? 1) > 0 } }
        func look() -> Seen {
            Seen(greeting: top(parts.greeting), composer: top(parts.composer), footer: top(parts.footer), message: top(parts.message), shown: shown(parts.message))
        }
        let limit = ContinuousClock.now + .seconds(30)
        while parts.composer.bounds.height != 60 || parts.footer.bounds.height != 32, .now < limit { try await Task.sleep(for: .milliseconds(16)) }
        try #require(parts.composer.bounds.height == 60, "the window was never laid out")
        stage.late = late
        var seen = [look()], after = 0
        FirstMessageFlight.shared.arm(runId: run, from: FirstMessageFlight.shared.composer)
        stage.home = false
        // A loaded Mac can be late: the second counts from the message in its chat.
        while after < 60, .now < limit {
            try await Task.sleep(for: .milliseconds(16))
            seen.append(look())
            if after > 0 || (seen.last!.message != nil && parts.message.bounds.height == 40) { after += 1 }
            if answer, let m = seen.last!.message, seen.last!.shown, m > seen[0].composer! - 20 { stage.answered = true }
        }
        try #require(after == 60, "the message never came")
        return seen
    }

    @Test func reduceMotionPutsEveryPartInPlaceAtOnce() async throws {
        let seen = try await looks(reduced: true)
        let first = seen.first!, last = seen.last!
        #expect(first.composer != last.composer)
        #expect(seen.allSatisfy { $0.composer == first.composer || $0.composer == last.composer }, "the composer slides: \(seen.map(\.composer))")
        #expect(seen.allSatisfy { $0.greeting == nil || $0.greeting == first.greeting }, "the greeting slides: \(seen.map(\.greeting))")
        #expect(seen.allSatisfy { $0.footer == nil || $0.footer == first.footer }, "the row under the composer slides: \(seen.map(\.footer))")
        #expect(last.greeting == nil && last.footer == nil)
        // The space for the composer is known one layout later: two places at most, none between them.
        let places = Set(seen.compactMap(\.message))
        #expect(places.count <= 2, "the message slides: \(seen.map(\.message))")
    }

    /// Every look that shows the message, with the composer in the same look.
    private func way(_ seen: [Seen]) -> [(message: CGFloat, composer: CGFloat)] {
        seen.filter(\.shown).compactMap { look in look.message.map { ($0.rounded(), look.composer!.rounded()) } }
    }

    /// The space for the composer is not known when the message leaves: without it, the place of the message is behind the composer.
    @Test(arguments: [0, 60, 120]) func theMessageLeavesFromTheComposerAndGoesDownWithIt(late: Int) async throws {
        let seen = try await looks(reduced: false, late: late), way = way(seen), places = way.map(\.message)
        let start = seen[0].composer! - 40, end = places.last!
        #expect(way.allSatisfy { $0.message + 40 <= $0.composer + 1 }, "behind the composer: \(way)")
        // The first look can come late: the message is then as far on its way as the composer.
        #expect(places[0] - start <= way[0].composer - seen[0].composer! + 1, "it leaves from \(places[0]), not from \(start)")
        #expect(zip(places, places.dropFirst()).allSatisfy { $0 <= $1 || ($0 > end && $0 < end + 12) } && Set(places).count > 5, "\(places)")
        #expect(end > start + 100, "\(places)")
    }

    /// One way, not two: the page of the host comes while the message goes down.
    @Test func theAnswerBendsTheWayOfTheMessage() async throws {
        let alone = way(try await looks(reduced: false)).last!.message
        var way: [(message: CGFloat, composer: CGFloat)] = []
        // On a loaded Mac the answer can come too late to join on the way: once more then.
        for _ in 0..<5 where !way.contains(where: { $0.message > alone - 180 && $0.message < alone - 115 }) {
            way = self.way(try await looks(reduced: false, answer: true))
        }
        let places = way.map(\.message)
        #expect(way.allSatisfy { $0.message + 40 <= $0.composer + 1 }, "behind the composer: \(way)")
        #expect(places.last == alone - 110, "92 and the space between two rows: \(places)")
        #expect(places.max()! < alone - 40, "it lands, then goes up: \(places)")
        #expect(Set(places).count > 5, "\(places)")
    }

    @Test func withoutReduceMotionTheComposerTravels() async throws {
        let seen = try await looks(reduced: false)
        let (start, end) = (seen.first!.composer!, seen.last!.composer!)
        #expect(seen.contains { $0.composer! > start + 1 && $0.composer! < end - 1 }, "\(seen.map(\.composer))")
    }
}
#endif
