#if os(macOS)
import AppKit
@testable import FondationKit
import SwiftUI
import Testing

/// The first message of a new chat with Reduce Motion: the composer, the message and the greeting never slide (#26).
@MainActor @Suite(.serialized) struct HomeChatMotionTests {
    final class Stage: ObservableObject { @Published var home = true }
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
                    Probe(view: parts.message).frame(width: 200, height: 40).firstMessageFlight(messageId)
                    ComposerInsetMotion(inset) { Color.clear.frame(height: max(1, $0 + 12)) }
                }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
        }

        private func column(_ home: Bool) -> some View {
            VStack(spacing: 0) {
                if home { Probe(view: parts.greeting).frame(width: 300, height: 84).transition(HomeChatMotion.part(reduced)) }
                Probe(view: parts.composer).frame(width: 300, height: 60)
                if home { Probe(view: parts.footer).frame(width: 300, height: 32).transition(HomeChatMotion.part(reduced)) }
            }
            .padding(.bottom, home ? 0 : 20)
            .composerInset($inset, draft: home ? nil : "A", files: { 0 })
            .animation(reduced ? nil : FMotion.travel) { $0.offset(y: home ? -250 : 0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private struct Seen { var greeting: CGFloat?, composer: CGFloat?, footer: CGFloat?, message: CGFloat? }

    /// Where each part stands, one look per frame of 60 per second: on the home, then for one second after the send.
    private func looks(reduced: Bool) async throws -> [Seen] {
        let stage = Stage(), parts = Parts(), run = "run_\(UUID().uuidString)"
        let screen = Screen(stage: stage, parts: parts, messageId: FondationStoreViewModel.localMessageId(run), reduced: reduced)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 500, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: screen.environment(\._accessibilityReduceMotion, reduced))
        window.orderBack(nil)
        defer { window.close() }
        func top(_ v: NSView) -> CGFloat? { v.window == nil ? nil : 700 - v.convert(v.bounds, to: nil).maxY }
        func look() -> Seen { Seen(greeting: top(parts.greeting), composer: top(parts.composer), footer: top(parts.footer), message: top(parts.message)) }
        let limit = ContinuousClock.now + .seconds(30)
        while parts.composer.bounds.height != 60 || parts.footer.bounds.height != 32, .now < limit { try await Task.sleep(for: .milliseconds(16)) }
        try #require(parts.composer.bounds.height == 60, "the window was never laid out")
        var seen = [look()], after = 0
        FirstMessageFlight.shared.arm(runId: run)
        stage.home = false
        // A loaded Mac can be late: the second counts from the message in its chat.
        while after < 60, .now < limit {
            try await Task.sleep(for: .milliseconds(16))
            seen.append(look())
            if after > 0 || (seen.last!.message != nil && parts.message.bounds.height == 40) { after += 1 }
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

    @Test func withoutReduceMotionTheComposerTravels() async throws {
        let seen = try await looks(reduced: false)
        let (start, end) = (seen.first!.composer!, seen.last!.composer!)
        #expect(seen.contains { $0.composer! > start + 1 && $0.composer! < end - 1 }, "\(seen.map(\.composer))")
    }
}
#endif
