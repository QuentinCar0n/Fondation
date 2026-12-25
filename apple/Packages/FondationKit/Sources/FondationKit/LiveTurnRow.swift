import SwiftUI

// The live line at the end of a chat (issue #23): when it shows, and how it comes and goes. One
// place for the Mac, the iPhone, the iPad and the side chat. The line fades while its height grows
// or shrinks, so the answer above it never jumps. With Reduce Motion it changes at once. A text that comes
// where the line was takes its height in one frame: with both heights the rows go too high, then back.
// A text being written says itself that the turn is live, so the line is gone. Under a text that came
// whole the line stays in view for a moment, without a height: most often a step follows at once.

extension AgentThinkingIndicator {
    /// Whether the live line shows under a chat.
    public enum Presence: Equatable, Sendable {
        case hidden, shown
        /// The last thing in the chat is a finished text and the turn still runs: the turn ends in a
        /// moment, or the agent prepares its next step. The line shows only when that takes a while.
        case afterPause
        /// The answer is being written: it says itself that the turn is live.
        case writing
    }

    /// How long a finished text stays alone at the end of the chat before the line comes back. A text that
    /// did not grow for as long counts as finished: some agents never say that theirs has ended.
    static let pause: Duration = .seconds(2)

    /// How much of the last text is written. A streamed text grows outside of the page (`TimelineLiveStream`),
    /// so the page alone says that it stopped.
    @MainActor static func written(_ page: TimelinePage) -> Int {
        guard let last = page.items.last else { return 0 }
        return TimelineLiveStream.shared.latestText(id: last.id, shown: last).utf8.count
    }

    public static func presence(_ page: TimelinePage) -> Presence {
        let run = page.thread.runState
        guard run.isWorking, run.kind != "compacting" else { return .hidden }
        guard let last = page.items.last, last.kind.type == "assistant_message", last.runId == run.runId else { return .shown }
        // A finished answer, the turn only saves its checkpoint: nothing left to say.
        if last.kind.streaming != true, run.kind == "awaiting_checkpoint" { return .hidden }
        return last.kind.streaming == true ? .writing : .afterPause
    }
}

/// Tells when a text stopped growing, from its length read every `interval`.
struct TextStillness {
    static let interval: Duration = .milliseconds(250)
    private var length: Int
    private var still: Duration = .zero

    init(length: Int) { self.length = length }

    /// True once the length has not changed for `AgentThinkingIndicator.pause`.
    mutating func stopped(at now: Int) -> Bool {
        still = now == length ? still + Self.interval : .zero
        length = now
        return still >= AgentThinkingIndicator.pause
    }
}

/// What the live line shows.
public enum LiveLineLook: Equatable, Sendable {
    /// Mark, step in words, timer, and a chevron when it opens the steps of the turn.
    case words
    /// As `words`, after a text that stopped growing: nothing is being written.
    case textStopped
}

public extension EnvironmentValues {
    @Entry var liveLineLook = LiveLineLook.words
}

/// Keeps `row` under a chat while its turn needs a live sign, and brings it in and out.
public struct LiveTurnRow<Row: View>: View {
    let page: TimelinePage
    let row: (TimelinePage) -> Row

    public init(page: TimelinePage, @ViewBuilder row: @escaping (TimelinePage) -> Row) {
        self.page = page
        self.row = row
    }

    public var body: some View {
        // A chat that opens shows its line at once: another chat is another view.
        LiveTurnRowBody(page: page, row: row).id(page.thread.id)
    }
}

private struct LiveTurnRowBody<Row: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let page: TimelinePage
    let row: (TimelinePage) -> Row
    @State private var open: Bool
    @State private var mounted: Bool
    @State private var look = LiveLineLook.words
    @State private var last = LastPage()
    /// The last row of the chat when the line came in or was last due.
    @State private var under: String?

    /// The page of the last frame where the line was due: its words and its timer stay as they were
    /// while it fades out.
    private final class LastPage { var page: TimelinePage? }

    private struct Step: Equatable {
        let presence: AgentThinkingIndicator.Presence
        let item: String?
        let length: Int
    }

    init(page: TimelinePage, row: @escaping (TimelinePage) -> Row) {
        self.page = page
        self.row = row
        let shown = AgentThinkingIndicator.presence(page) == .shown
        _open = State(initialValue: shown)
        _mounted = State(initialValue: shown)
        _under = State(initialValue: page.items.last?.id)
    }

    var body: some View {
        let presence = AgentThinkingIndicator.presence(page)
        let replaced = self.replaced
        CollapsingHeight(open: open && !replaced ? 1 : 0) {
            if mounted, !replaced || presence == .afterPause { row(drawn(presence)).environment(\.liveLineLook, look) }
        }
        // The height leaves at once, and comes back smoothly when a step follows the text.
        .animation(replaced || reduceMotion ? nil : .easeOut(duration: 0.25), value: replaced)
        .opacity(open ? 1 : 0)
        .allowsHitTesting(open)
        .task(id: Step(presence: presence, item: page.items.last?.id, length: page.items.last?.kind.text?.utf8.count ?? 0)) {
            await follow(presence)
        }
    }

    /// A text came where the line was. Read from the page and not kept in a state: it counts in the same frame.
    private var replaced: Bool {
        guard AgentThinkingIndicator.presence(page) != .shown, let text = page.items.last else { return false }
        return text.kind.type == "assistant_message" && text.id != under
    }

    private func drawn(_ presence: AgentThinkingIndicator.Presence) -> TimelinePage {
        let leaves = presence == .hidden || presence == .writing && look != .textStopped
        if leaves, let kept = last.page { return kept }
        last.page = page
        return page
    }

    private func follow(_ presence: AgentThinkingIndicator.Presence) async {
        switch presence {
        case .shown: set(.words)
        case .hidden: set(nil)
        case .writing: await watch()
        case .afterPause:
            if open, look == .textStopped, !replaced { set(.words); return }
            if open {
                // Most texts are followed at once by a step: no blink between the two.
                guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
            }
            set(nil)
            guard await paused() else { return }
            set(.words)
        }
    }

    /// No line while the text grows, its words while the text stands still.
    private func watch() async {
        var text = TextStillness(length: AgentThinkingIndicator.written(page))
        set(nil)
        while (try? await Task.sleep(for: TextStillness.interval)) != nil {
            set(text.stopped(at: AgentThinkingIndicator.written(page)) ? .textStopped : nil)
        }
    }

    /// False when something moved before the end of the pause.
    private func paused() async -> Bool {
        (try? await Task.sleep(for: AgentThinkingIndicator.pause)) != nil
    }

    /// Nil: the line leaves, with the look it has.
    private func set(_ next: LiveLineLook?) {
        let gone = replaced && AgentThinkingIndicator.presence(page) != .afterPause
        let fades = !reduceMotion && !(next == nil && gone)
        if next != nil { under = page.items.last?.id }
        guard open != (next != nil) || next != nil && look != next else { return }
        if next != nil { mounted = true }
        withAnimation(fades ? .easeOut(duration: 0.25) : nil) {
            open = next != nil
            if let next { look = next }
        } completion: {
            if !open { mounted = false }
        }
    }
}

/// Gives its content a part of its height (0 to 1), from the top. `open` animates frame by frame, so
/// a list that measures its rows follows it.
struct CollapsingHeight: Layout {
    var open: CGFloat
    var animatableData: CGFloat {
        get { open }
        set { open = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: size.width, height: size.height * min(1, max(0, open)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: proposal.width, height: nil))
    }
}

/// The live line under the open chat of the Mac, and under a side chat on every platform.
public struct ThreadLiveRow: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let page: TimelinePage
    let insets: EdgeInsets

    /// `insets`: the space around the line in its list. It comes and goes with the line.
    public init(store: FondationStoreViewModel, page: TimelinePage, insets: EdgeInsets = EdgeInsets()) {
        self.store = store
        self.page = page
        self.insets = insets
    }

    public var body: some View {
        // The list may hold a copy of an older page: the store has the one of now.
        let now = store.currentPage.flatMap { $0.thread.id == page.thread.id ? $0 : nil } ?? page
        LiveTurnRow(page: now) { shown in
            ThreadWorkingIndicator(store: store, page: shown,
                                   palette: .init(fg: FStyle.fg(scheme), muted: FStyle.fgMuted(scheme), tertiary: FStyle.textDim(scheme)))
                .frame(minHeight: 28, alignment: .leading)
                .accessibilityIdentifier("thinking-row")
                .padding(insets)
        }
    }
}

/// A side chat's messages with their live line under them.
struct SideChatLiveRow: ViewModifier {
    let store: FondationStoreViewModel

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content
            if let page = store.sideChatPage {
                ThreadLiveRow(store: store, page: page, insets: EdgeInsets(top: 14, leading: 0, bottom: 0, trailing: 0))
            }
        }
    }
}
