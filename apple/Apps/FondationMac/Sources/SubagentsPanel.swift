import FondationKit
import SwiftUI

// Surface "Subagents" du panneau droit (ThreadSubagentsPanel.tsx + SideThreadPane.tsx) :
// - liste des sous-agents du fil courant, groupés par workflow (expand/collapse, "Stop entire workflow"),
// - par ligne : "Open in main view", "Stop subagent" (en cours), "Retry" (échec),
// - ouverture d'un sous-agent dans le panneau : en-tête "Back to subagents", "Open in main view",
//   "Stop subagent", "Stop entire workflow", fil en lecture seule.
// Le groupe workflow de Fondation est `groupName` du fil enfant (posé par le moteur de workflows).

/// Subagent the panel should open, set by a click on a subagent card in the thread.
@MainActor @Observable
final class SubagentPanelRoute {
    static let shared = SubagentPanelRoute()
    var pendingId: String?
}

struct SubagentsPanelView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let subagents: [ThreadSummary]
    let onOpenInMainView: (ThreadSummary) -> Void
    let onClose: () -> Void
    @State private var openId: String?
    @State private var collapsed: Set<String> = []
    @State private var hovered: String?
    @State private var stopped: Set<String> = []
    @State private var page: TimelinePage?

    /// Données de démonstration pour les preuves (FONDATION_SUBAGENTS_TEST=1), sans agent réel.
    static var testSubagents: [ThreadSummary] {
        guard ProcessInfo.processInfo.environment["FONDATION_SUBAGENTS_TEST"] == "1" else { return [] }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func t(_ id: String, _ title: String, _ kind: String, _ group: String?) -> String {
            let g = group.map { "\"\($0)\"" } ?? "null"
            return """
            {"id":"\(id)","project_id":"prj","parent_thread_id":"thr_a","link_origin":null,"title":"\(title)","branch":null,"worktree_path":null,
             "provider_instance_id":"claude-default","model_id":null,"runtime_mode":"auto","interaction_mode":"default",
             "run_state":{"kind":"\(kind)"},"settled_at_ms":null,"snoozed_until_ms":null,"pinned":false,"group_name":\(g),
             "is_side_chat":false,"queued_turns":0,"last_seq":3,"pending_approvals":0,"diff_added":0,"diff_removed":0,"updated_at_ms":\(now - 60_000)}
            """
        }
        let rows = [t("sub_1", "Map the vault unlock flow", "running", "Passkey review"),
                    t("sub_2", "Check Safari autofill tests", "failed", "Passkey review"),
                    t("sub_3", "Summarize open issues", "running", nil)]
        return rows.compactMap { try? JSONDecoder().decode(ThreadSummary.self, from: Data($0.utf8)) }
    }

    private func isStopped(_ t: ThreadSummary) -> Bool { stopped.contains(t.id) }
    private func isRunning(_ t: ThreadSummary) -> Bool { t.runState.isWorking && !isStopped(t) }
    private func isFailed(_ t: ThreadSummary) -> Bool { t.runState.kind == "failed" || t.runState.kind == "error" }
    /// The agent's card in the open chat: it knows "Waiting for a slot" and "Paused" (#12).
    private func card(_ t: ThreadSummary) -> SubagentCard? {
        store.currentPage?.items.last { $0.kind.type == "subagent" && $0.kind.childThreadId == t.id }.map { SubagentCard($0, child: t) }
    }
    private func canRetry(_ t: ThreadSummary) -> Bool { card(t)?.canRetry ?? isFailed(t) }

    private var groups: [(name: String?, members: [ThreadSummary])] {
        var order: [String?] = []
        var map: [String: [ThreadSummary]] = [:]
        for s in subagents {
            let k = s.groupName ?? ""
            if map[k] == nil { order.append(s.groupName); map[k] = [] }
            map[k]?.append(s)
        }
        return order.map { ($0, map[$0 ?? ""] ?? []) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let id = openId, let t = subagents.first(where: { $0.id == id }) {
                detail(t)
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(FStyle.canvas(scheme))
        .environment(\.mediaHost, store.baseURL)
        // A subagent card clicked in the thread opens here (Settings > Chat > Open subagents in).
        .onChange(of: SubagentPanelRoute.shared.pendingId, initial: true) { _, id in
            guard let id else { return }
            SubagentPanelRoute.shared.pendingId = nil
            page = nil
            openId = id
        }
    }

    // MARK: Liste

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if subagents.isEmpty {
                    Text("No agents yet").textFont(13).foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(maxWidth: .infinity).padding(.top, 40)
                }
                ForEach(groups, id: \.name) { g in
                    if let name = g.name {
                        groupHeader(name, members: g.members)
                        if !collapsed.contains(name) {
                            ForEach(g.members) { row($0, indent: 26, workflow: name) }
                        }
                    } else {
                        ForEach(g.members) { row($0, indent: 8, workflow: nil) }
                    }
                }
            }
            .padding(8)
        }
    }

    private func groupHeader(_ name: String, members: [ThreadSummary]) -> some View {
        let open = !collapsed.contains(name)
        let running = members.filter(isRunning).count
        return HStack(spacing: 6) {
            Button { if open { collapsed.insert(name) } else { collapsed.remove(name) } } label: {
                HStack(spacing: 6) {
                    FIcon(name: open ? .chevronDown : .chevronRight, size: 13, color: FStyle.fgMuted(scheme))
                    FIcon(name: .bot, size: 15, color: FStyle.fgMuted(scheme))
                    Text(name).textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                    Text(running > 0 ? "\(running) running" : "\(members.count)").textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(open ? "Collapse \(name)" : "Expand \(name)")
            if running > 0 {
                iconButton("stop.fill", help: "Stop entire workflow", label: "Stop workflow \(name)", destructive: true, visible: hovered == "g:" + name) {
                    stopWorkflow(members)
                }
            }
        }
        .padding(.horizontal, 8).frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovered == "g:" + name ? FStyle.fg(scheme).opacity(0.05) : .clear))
        .onHover { hovered = $0 ? "g:" + name : (hovered == "g:" + name ? nil : hovered) }
    }

    private func row(_ t: ThreadSummary, indent: CGFloat, workflow: String?) -> some View {
        HStack(spacing: 6) {
            // Title, then one status line with the live time (#17).
            Button { open(t) } label: {
                AgentRunRow(title: AgentRunText.cleanTitle(t.title, role: nil), state: runState(t),
                            startedAt: t.runState.startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                            endedAt: endedAt(t), note: card(t)?.note)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open subagent \(t.title)")
            .accessibilityValue(statusText(t))
            let show = hovered == t.id
            iconButton("arrow.up.left.and.arrow.down.right", help: "Open in main view", label: "Open in main view", visible: show) { onOpenInMainView(t) }
            if isRunning(t) {
                iconButton("stop.fill", help: "Stop subagent", label: "Stop subagent \(t.title)", destructive: true, visible: show) { stop(t) }
            }
            if canRetry(t) {
                // Always shown: a button that waits for the pointer does not exist for VoiceOver.
                iconButton("arrow.clockwise", help: "Retry", label: "Retry \(t.title)") { retry(t) }
            }
        }
        .padding(.leading, indent).padding(.trailing, 8).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hovered == t.id ? FStyle.fg(scheme).opacity(0.05) : .clear))
        .onHover { hovered = $0 ? t.id : (hovered == t.id ? nil : hovered) }
        .contextMenu {
            if let card = card(t) {
                SubagentCardActions(childThreadId: t.id, canPromote: card.canPromote, canRetry: card.canRetry, store: store)
            }
        }
    }

    // MARK: Détail (SideThreadPane en mode sous-agent)

    private func detail(_ t: ThreadSummary) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                iconButton("chevron.left", help: "Back to subagents", label: "Back to subagents") { openId = nil; page = nil }
                statusGlyph(t)
                Text(t.title).textFont(12, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                Spacer(minLength: 4)
                iconButton("arrow.up.left.and.arrow.down.right", help: "Open in main view", label: "Open in main view") { onOpenInMainView(t) }
                if isRunning(t) {
                    iconButton("stop.fill", help: "Stop subagent", label: "Stop subagent", destructive: true) { stop(t) }
                }
                if let w = t.groupName {
                    let members = subagents.filter { $0.groupName == w }
                    if members.contains(where: isRunning) {
                        iconButton("stop.circle", help: "Stop entire workflow", label: "Stop entire workflow", destructive: true) { stopWorkflow(members) }
                    }
                }
                iconButton("xmark", help: "Close", label: "Close subagents panel", action: onClose)
            }
            .padding(.leading, 6).padding(.trailing, 4).frame(height: 36)
            Rectangle().fill(FStyle.border(scheme)).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(page?.items ?? []) { item in
                        TurnItemRow(item: item, liveCommandOutput: nil, callbacks: TurnItemCallbacks())
                    }
                }
                .padding(16)
            }
            Text("Read only. These subagents cannot take messages.")
                .textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                .frame(maxWidth: .infinity).padding(10)
        }
        .task(id: t.id) { await load(t.id) }
    }

    // MARK: Actions

    private func open(_ t: ThreadSummary) { openId = t.id }

    private func load(_ id: String) async {
        let url = store.baseURL.appendingPathComponent("api/threads/\(id)")
        if let (data, _) = try? await DaemonClient.shared.data(from: url) {
            page = try? JSONDecoder().decode(TimelinePage.self, from: data)
        }
    }

    private func stop(_ t: ThreadSummary) {
        stopped.insert(t.id)
        Task { await store.cancelRun(threadId: t.id) }
    }

    private func stopWorkflow(_ members: [ThreadSummary]) {
        for m in members where isRunning(m) { stop(m) }
    }

    private func retry(_ t: ThreadSummary) {
        stopped.remove(t.id)
        Task {
            if t.linkOrigin == "delegate" {
                // Its task again, in a new agent.
                await store.retrySubagent(threadId: t.id)
            } else {
                // A workflow's agent has no task of its own to start again: it is asked to go on.
                await store.sendTurn(text: "Retry", threadId: t.id)
            }
        }
    }

    // MARK: Rendu

    private func statusText(_ t: ThreadSummary) -> String {
        if isStopped(t) { return "Stopped" }
        if let card = card(t) {
            return AgentRunText.status(card.state, startedAt: nil, endedAt: nil, now: Date(), note: card.note)
        }
        if isFailed(t) { return "Failed" }
        switch t.runState.kind {
        case "starting": return "Starting"
        case "running", "compacting", "awaiting_checkpoint": return "Running"
        case "awaiting_input": return "Waiting"
        default: return "Done"
        }
    }

    private func runState(_ t: ThreadSummary) -> AgentRunState {
        if isStopped(t) { return .stopped }
        return card(t)?.state ?? AgentRunState(t)
    }

    private func endedAt(_ t: ThreadSummary) -> Date? {
        guard let d = t.runState.durationMs, let s = t.runState.startedAtMs else { return nil }
        return Date(timeIntervalSince1970: Double(s + Int64(d)) / 1000)
    }

    @ViewBuilder private func statusGlyph(_ t: ThreadSummary) -> some View {
        if isRunning(t) {
            FondationProcessingMark(size: 15, color: FStyle.textMuted(scheme)).frame(width: 14, height: 14)
        } else if isFailed(t) && !isStopped(t) {
            Image(systemName: "exclamationmark.circle").glyphFont(12).foregroundStyle(FStyle.stop).frame(width: 14)
        } else if isStopped(t) {
            Image(systemName: "stop.circle").glyphFont(12).foregroundStyle(FStyle.fgMuted(scheme)).frame(width: 14)
        } else {
            Image(systemName: "checkmark.circle").glyphFont(12).foregroundStyle(FStyle.done).frame(width: 14)
        }
    }

    private func iconButton(_ symbol: String, help: String, label: String, destructive: Bool = false, visible: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).glyphFont(11)
                .foregroundStyle(destructive ? FStyle.stop : FStyle.fgMuted(scheme))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(FRowButtonStyle())
        .opacity(visible ? 1 : 0)
        .help(help)
        .accessibilityLabel(label)
    }
}
