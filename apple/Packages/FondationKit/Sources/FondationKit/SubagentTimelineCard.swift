import SwiftUI

// A subagent card in the thread (`subagent` item), issue #17: the agent's title (the model's
// title of its thread, else its role), one status line with the live time, a chevron when its
// thread opens. It replaced "Subagent · <role>" over the child thread id in monospace.

struct SubagentTimelineCard: View {
    let item: TurnItem
    let child: ThreadSummary?
    let onOpen: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store

    var body: some View {
        let card = SubagentCard(item, child: child)
        Button {
            if let cid = item.kind.childThreadId { onOpen(cid) }
        } label: {
            AgentRunRow(title: card.title, state: card.state, startedAt: card.startedAt, endedAt: card.endedAt, note: card.note) {
                if item.kind.childThreadId != nil {
                    Image(systemName: "chevron.right")
                        .glyphFont(11, weight: .semibold)
                        .foregroundStyle(FStyle.textDim(scheme))
                }
            }
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(FStyle.fg(scheme).opacity(scheme == .dark ? 0.05 : 0.035)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Subagent, \(card.title)")
        // The label replaces the words of the row, so the state is said here, without the running clock.
        .accessibilityValue(AgentRunText.status(card.state, startedAt: nil, endedAt: nil, now: Date(), note: card.note))
        // [ios-parity2] Thread-work-log: agent row, long press to copy.
        .accessibilityHint(item.kind.childThreadId != nil ? "Opens this agent's chat. Long press for more." : "Long press to copy.")
        // Long press or right click: Stop, Retry, "Open as Chat" (#12) and Copy.
        .contextMenu {
            SubagentCardActions(childThreadId: card.childThreadId, canPromote: card.canPromote, canRetry: card.canRetry, canStop: card.canStop,
                                copyText: "Subagent · \(card.title)", store: store)
        }
    }
}
