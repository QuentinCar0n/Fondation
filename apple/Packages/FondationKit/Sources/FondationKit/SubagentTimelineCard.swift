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
    @Environment(\.timelineStore) private var store

    /// A daemon that keeps the card in step with its child (#12) writes its times: the card is then
    /// the truth (it knows "Waiting to start", which an idle child thread cannot tell).
    private var liveCard: Bool { SubagentCardState.isLive(item.kind) }
    private var state: AgentRunState {
        if liveCard { return AgentRunState(cardStatus: item.kind.status) }
        return child.map(AgentRunState.init) ?? AgentRunState(cardStatus: item.kind.status)
    }
    private var title: String { AgentRunText.cleanTitle(child?.title ?? item.kind.title, role: item.kind.role) }
    private var startedAt: Date? {
        let ms = liveCard ? item.kind.startedAtMs : (child?.runState.startedAtMs ?? item.createdAtMs)
        return ms.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
    private var endedAt: Date? {
        if liveCard { return item.kind.endedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        guard let c = child, let d = c.runState.durationMs, let s = c.runState.startedAtMs else { return nil }
        return Date(timeIntervalSince1970: Double(s + Int64(d)) / 1000)
    }
    /// What a waiting agent asks for.
    private var note: String? {
        if item.kind.status == SubagentCardState.promoted { return "Opened as a chat" }
        return state == .waiting ? SubagentCardState.waitNote(item.kind.pendingRequestKind) : nil
    }

    var body: some View {
        Button {
            if let cid = item.kind.childThreadId { onOpen(cid) }
        } label: {
            AgentRunRow(title: title, state: state, startedAt: startedAt, endedAt: endedAt, note: note) {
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
        .accessibilityHint(item.kind.childThreadId != nil ? "Opens this agent's thread. Long press for more." : "Long press to copy.")
        // [ios-parity2] Long press: copy, and "Open as Chat" (#12) while the card follows its agent.
        .contextMenu {
            if SubagentCardState.canPromote(item.kind), let cid = item.kind.childThreadId, let store {
                Button { Task { await store.promoteSubagent(threadId: cid) } } label: {
                    Label("Open as Chat", systemImage: "arrow.up.forward.square")
                }
            }
            Button { copy("Subagent · \(title)") } label: { Label("Copy", systemImage: "doc.on.doc") }
        }
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
