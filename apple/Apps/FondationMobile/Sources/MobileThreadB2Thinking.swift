import SwiftUI
import FondationKit

/// [threads-B2] T3 ThreadThinkingRow (thread-work-log.tsx) : ligne vivante en fin de fil pendant un tour,
/// tant que la réponse ne s'écrit pas. Vue partagée avec le Mac : FondationKit AgentThinkingIndicator.
struct MobileThreadB2ThinkingRow: View {
    let page: TimelinePage

    static func shows(_ page: TimelinePage) -> Bool { AgentThinkingIndicator.shows(page) }

    var body: some View {
        if Self.shows(page) {
            AgentThinkingIndicator(providerInstanceId: page.thread.providerInstanceId,
                                   startedAtMs: page.thread.runState.startedAtMs,
                                   seed: page.thread.id,
                                   palette: .init(fg: T3M.fg, muted: T3M.muted, tertiary: T3M.tertiary))
                .frame(minHeight: 32, alignment: .leading)
                .accessibilityIdentifier("b2-thinking-row")
        }
    }
}
