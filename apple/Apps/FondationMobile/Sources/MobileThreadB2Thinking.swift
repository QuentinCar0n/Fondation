import SwiftUI
import FondationKit

/// [threads-B2] ThreadThinkingRow (thread-work-log.tsx) : ligne vivante en fin de fil pendant un tour,
/// tant que la réponse ne s'écrit pas. Vue partagée avec le Mac : FondationKit AgentThinkingIndicator.
struct MobileThreadB2ThinkingRow: View {
    let page: TimelinePage
    /// The item of the last row above the line. Nil: that row holds several.
    let last: TurnItem?
    /// The Mac answers. Offline, nothing proves the turn still runs: the row reads "Last seen
    /// working", still and without a timer (same words as the Mac inline row, InlineLastSeenWorking).
    var connected = true

    var body: some View {
        // The line comes and goes smoothly, and the row of the list follows its height (issue #23).
        LiveTurnRow(page: page, last: last, bar: ReadingMetrics.timelineGap + ReadingMetrics.answerBar.mobile / 2) {
            MobileThreadB2ThinkingLine(page: $0, connected: connected)
        }
    }

    /// The item of the last of these rows. Nil: that row holds several.
    static func last(_ blocks: [TimelineBlock]) -> TurnItem? {
        guard case .item(let item)? = blocks.last else { return nil }
        return item
    }

    /// How far the row reaches up: over the place of the action bar while the line stands in it, so the line is touched there.
    static func lead(last: TurnItem?, _ page: TimelinePage) -> CGFloat {
        guard page.thread.runState.isWorking, AgentThinkingIndicator.standsInBar(last: last, page) else { return 0 }
        return ReadingMetrics.timelineGap + ReadingMetrics.answerBar.mobile
    }

    /// The items the chat shows, after "Tool calls in chat".
    static func shown(_ page: TimelinePage) -> [TurnItem] {
        MobileToolCalls.visible(page.items, stored: UserDefaults.standard.string(forKey: MobilePref.toolCalls.key),
                                workingRunId: page.thread.runState.runId)
    }
}

private struct MobileThreadB2ThinkingLine: View {
    @UIModeSetting private var mode
    @Environment(\.liveLineLook) private var look
    let page: TimelinePage
    let connected: Bool

    var body: some View {
        if !connected {
            FStepsToggle(page: page, shownItems: MobileThreadB2ThinkingRow.shown(page)) {
                HStack(spacing: 7) {
                    Image(systemName: "clock").glyphFont(12).frame(width: 16)
                    Text("Last seen working").textFont(13.5)
                }
                .foregroundStyle(MStyle.muted)
                .frame(minHeight: 44, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            .accessibilityIdentifier("b2-thinking-row")
        } else if FActivity.usesActivityRow(mode) {
            // Simple mode, "Auto" indicator: "Running a command 29s", same row as the Mac.
            FPageActivityRow(page: page, shownItems: MobileThreadB2ThinkingRow.shown(page), fontSize: 13.5)
                .frame(minHeight: 32, alignment: .leading)
                .accessibilityIdentifier("b2-thinking-row")
        } else {
            HStack(spacing: 6) {
                AgentThinkingIndicator(providerInstanceId: page.thread.providerInstanceId,
                                       startedAtMs: page.thread.runState.startedAtMs,
                                       seed: page.thread.id,
                                       palette: .init(fg: MStyle.fg, muted: MStyle.muted, tertiary: MStyle.tertiary))
                    .layoutPriority(1)
                // The step the floating pill used to show ("Running tests"): this row is now the
                // only Working signal of the thread (issue #5).
                if look != .textStopped, let detail = InlineWorking.detail(thread: page.thread, items: page.items) {
                    InlineWorkingDetail(text: detail, color: MStyle.tertiary, fontSize: 14)
                }
            }
            .accessibilityElement(children: .combine)
            .frame(minHeight: 32, alignment: .leading)
            .accessibilityIdentifier("b2-thinking-row")
        }
    }
}
