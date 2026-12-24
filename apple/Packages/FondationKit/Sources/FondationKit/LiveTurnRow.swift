import SwiftUI

// The live line at the end of a chat (issue #23): when it shows, and how it comes and goes. One
// place for the Mac, the iPhone, the iPad and the side chat. The line fades while its height grows
// or shrinks, so the answer above it never jumps. With Reduce Motion it changes at once.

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

    /// The turn has steps and they are closed: the line stays as a chevron alone while the answer is written,
    /// so that they can be opened at any time (#7). `shown`: the items of the chat after its filter.
    public static func hasClosedSteps(_ page: TimelinePage, shown: [TurnItem]) -> Bool {
        let runId = page.thread.runState.runId
        return TimelineRunningWork.current(runId: runId) == .hidden && TimelinePlanRows.hasSteps(shown, runId: runId)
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
        // With the steps open the line stays: it is the control that closes them.
        if TimelineRunningWork.current(runId: run.runId) == .steps { return .shown }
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
    /// Mark, step in words, timer, and a chevron when the turn has steps.
    case words
    /// The chevron alone: the answer above is the live sign.
    case chevron
    /// As `words`, after a text that stopped growing: nothing is being written.
    case textStopped
}

public extension EnvironmentValues {
    @Entry var liveLineLook = LiveLineLook.words
}

/// Keeps `row` under a chat while its turn needs a live sign, and brings it in and out.
public struct LiveTurnRow<Row: View>: View {
    let page: TimelinePage
    let closedSteps: Bool
    let row: (TimelinePage) -> Row

    /// `closedSteps`: see `AgentThinkingIndicator.hasClosedSteps`.
    public init(page: TimelinePage, closedSteps: Bool, @ViewBuilder row: @escaping (TimelinePage) -> Row) {
        self.page = page
        self.closedSteps = closedSteps
        self.row = row
    }

    public var body: some View {
        // A chat that opens shows its line at once: another chat is another view.
        LiveTurnRowBody(page: page, closedSteps: closedSteps, row: row).id(page.thread.id)
    }
}

private struct LiveTurnRowBody<Row: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let page: TimelinePage
    let closedSteps: Bool
    let row: (TimelinePage) -> Row
    @State private var open: Bool
    @State private var mounted: Bool
    @State private var look: LiveLineLook
    @State private var last = LastPage()

    /// The page of the last frame where the line was due: its words and its timer stay as they were
    /// while it fades out.
    private final class LastPage { var page: TimelinePage? }

    private struct Step: Equatable {
        let presence: AgentThinkingIndicator.Presence
        let closedSteps: Bool
        let item: String?
        let length: Int
    }

    init(page: TimelinePage, closedSteps: Bool, row: @escaping (TimelinePage) -> Row) {
        self.page = page
        self.closedSteps = closedSteps
        self.row = row
        let presence = AgentThinkingIndicator.presence(page)
        let shown = presence == .shown || closedSteps && presence != .hidden
        _open = State(initialValue: shown)
        _mounted = State(initialValue: shown)
        _look = State(initialValue: presence == .shown ? .words : .chevron)
    }

    var body: some View {
        let presence = AgentThinkingIndicator.presence(page)
        CollapsingHeight(open: open ? 1 : 0) {
            if mounted { row(drawn(presence)).environment(\.liveLineLook, look) }
        }
        .opacity(open ? 1 : 0)
        .allowsHitTesting(open)
        .task(id: Step(presence: presence, closedSteps: closedSteps, item: page.items.last?.id, length: page.items.last?.kind.text?.utf8.count ?? 0)) {
            await follow(presence)
        }
    }

    private func drawn(_ presence: AgentThinkingIndicator.Presence) -> TimelinePage {
        let leaves = presence == .hidden || presence == .writing && !closedSteps && look != .textStopped
        if leaves, let kept = last.page { return kept }
        last.page = page
        return page
    }

    private func follow(_ presence: AgentThinkingIndicator.Presence) async {
        switch presence {
        case .shown:
            set(.words)
            // Its steps are open while it writes: the words change once the text stops growing.
            if page.items.last?.kind.type == "assistant_message", page.items.last?.kind.streaming == true { await watch(.words) }
        case .hidden: set(nil)
        case .writing: await watch(closedSteps ? .chevron : nil)
        case .afterPause:
            if open, look == .textStopped { set(.words); return }
            if open, look == .words {
                // Most texts are followed at once by a step: no blink between the two.
                guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
            }
            set(closedSteps ? .chevron : nil)
            guard await paused() else { return }
            set(.words)
        }
    }

    /// `look` while the text grows, the words while it stands still.
    private func watch(_ look: LiveLineLook?) async {
        var text = TextStillness(length: AgentThinkingIndicator.written(page))
        set(look)
        while (try? await Task.sleep(for: TextStillness.interval)) != nil {
            set(text.stopped(at: AgentThinkingIndicator.written(page)) ? .textStopped : look)
        }
    }

    /// False when something moved before the end of the pause.
    private func paused() async -> Bool {
        (try? await Task.sleep(for: AgentThinkingIndicator.pause)) != nil
    }

    /// Nil: the line leaves, with the look it has.
    private func set(_ next: LiveLineLook?) {
        guard open != (next != nil) || next != nil && look != next else { return }
        if next != nil { mounted = true }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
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
    @Environment(\.timelineStepsAreFlat) private var flat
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
        LiveTurnRow(page: now, closedSteps: !flat && AgentThinkingIndicator.hasClosedSteps(now, shown: TimelineToolCallFilter.shownNow(now))) { shown in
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
