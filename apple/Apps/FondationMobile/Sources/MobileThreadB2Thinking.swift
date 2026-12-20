import SwiftUI
import FondationKit

/// [threads-B2] ThreadThinkingRow (thread-work-log.tsx) : ligne vivante en fin de fil pendant un tour,
/// tant que la réponse ne s'écrit pas. Vue partagée avec le Mac : FondationKit AgentThinkingIndicator.
struct MobileThreadB2ThinkingRow: View {
    @UIModeSetting private var mode
    let page: TimelinePage
    /// The Mac answers. Offline, nothing proves the turn still runs: the row reads "Last seen
    /// working", still and without a timer (same words as the status strip, ThreadStatusLine).
    var connected = true

    static func shows(_ page: TimelinePage) -> Bool { AgentThinkingIndicator.shows(page) }

    var body: some View {
        if Self.shows(page), !connected {
            HStack(spacing: 7) {
                Image(systemName: "clock").font(.system(size: 12)).frame(width: 16)
                Text("Last seen working").font(.system(size: 13.5))
            }
            .foregroundStyle(MStyle.muted)
            .frame(minHeight: 32, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("b2-thinking-row")
        } else if Self.shows(page), FActivity.usesActivityRow(mode) {
            // Simple mode, "Auto" indicator: "Running a command 29s", same row as the Mac.
            FPageActivityRow(page: page, fontSize: 13.5)
                .frame(minHeight: 32, alignment: .leading)
                .accessibilityIdentifier("b2-thinking-row")
        } else if Self.shows(page) {
            AgentThinkingIndicator(providerInstanceId: page.thread.providerInstanceId,
                                   startedAtMs: page.thread.runState.startedAtMs,
                                   seed: page.thread.id,
                                   palette: .init(fg: MStyle.fg, muted: MStyle.muted, tertiary: MStyle.tertiary))
                .frame(minHeight: 32, alignment: .leading)
                .accessibilityIdentifier("b2-thinking-row")
        }
    }
}
