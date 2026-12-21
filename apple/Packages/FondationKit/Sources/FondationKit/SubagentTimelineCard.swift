import SwiftUI
#if os(macOS)
import AppKit
#endif

// A subagent card in the thread (`subagent` item), issue #17: the agent's title (the model's
// title of its thread, else its role), one status line with the live time, a chevron when its
// thread opens. It replaced "Subagent · <role>" over the child thread id in monospace.

struct SubagentTimelineCard: View {
    let item: TurnItem
    let child: ThreadSummary?
    let onOpen: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    private var state: AgentRunState { child.map(AgentRunState.init) ?? AgentRunState(cardStatus: item.kind.status) }
    private var title: String { AgentRunText.cleanTitle(child?.title, role: item.kind.role) }
    private var startedAt: Date? {
        let ms = child?.runState.startedAtMs ?? item.createdAtMs
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }
    private var endedAt: Date? {
        guard let c = child, let d = c.runState.durationMs, let s = c.runState.startedAtMs else { return nil }
        return Date(timeIntervalSince1970: Double(s + Int64(d)) / 1000)
    }

    var body: some View {
        Button {
            if let cid = item.kind.childThreadId { onOpen(cid) }
        } label: {
            AgentRunRow(title: title, state: state, startedAt: startedAt, endedAt: endedAt) {
                if item.kind.childThreadId != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FStyle.textDim(scheme))
                }
            }
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(FStyle.fg(scheme).opacity(scheme == .dark ? 0.05 : 0.035)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Subagent, \(title)")
        // [ios-parity2] Thread-work-log: agent row, long press to copy.
        .accessibilityHint(item.kind.childThreadId != nil ? "Opens this agent's thread. Long press to copy." : "Long press to copy.")
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
            let text = "Subagent · \(title)"
            #if os(iOS)
            UIPasteboard.general.string = text
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #endif
        })
    }
}
