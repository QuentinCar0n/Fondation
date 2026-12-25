import FondationKit
import SwiftUI
import UIKit

// [threads-B] iOS subagent surfaces of a thread:
// - thread-subagent-group.tsx: subagent cards of a turn in the feed (provider mark, title, elapsed,
//   status, dot), hints "Opens this agent's thread" / "Provider-managed agent", "Show N more" / "Show less".
// - ThreadFeed.tsx run fold chip "N agents" (Open agents, ...), ThreadAgentsSheet.tsx "Agents".
// - useSubagentStop.ts: "Stop agent <label>", confirm "Stop agent?", alert "Could not stop agent".
// - NativeChildWorkSheet.tsx: "Subagent work" (daemon GET /api/threads/{id}/native-child-work).
// Fondation subagent cards are `subagent` items; their child thread carries the live status.

/// One subagent card with its live status (child thread run state when it exists).
struct MobileThreadBAgent: Identifiable, Equatable {
    let id: String
    let childThreadId: String?
    let title: String
    let status: String
    let provider: String?
    let startedAtMs: Int64?
    let completedAtMs: Int64?
    /// Linked machine that runs it (task delegated there), subagentThreadTarget `linked`.
    var linkedEnvironmentId: String? = nil
    var linkedLabel: String? = nil
    /// What a waiting agent asks for, or "Opened as a chat".
    var cardNote: String? = nil
    var canPromote = false
    var canRetry = false
    var canStop = false

    /// The status line's note: what it asks for, and the machine it runs on.
    var note: String? {
        let parts = [cardNote, linkedLabel.map { "on \($0)" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    var live: Bool { status == "running" || status == "pending" }
    var statusLabel: String {
        switch status {
        case "pending", "running": return "Working"
        case "waiting": return "Waiting"
        case "idle": return "Idle"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        case "waiting_to_start": return "Waiting to start"
        case "waiting_for_slot": return "Waiting for a slot"
        case "paused": return "Paused"
        default: return "Interrupted"
        }
    }
    var tone: Color {
        if live { return MStyle.primary }
        if status == "completed" { return FStyle.hex(0x22C55E) }
        if status == "failed" { return MStyle.danger }
        return MStyle.muted
    }
    var startDate: Date? { startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    var endDate: Date? { completedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    func elapsed(now: Date) -> String? {
        guard let s = startedAtMs else { return nil }
        let end = live ? Int64(now.timeIntervalSince1970 * 1000) : (completedAtMs ?? 0)
        guard end > s else { return nil }
        return FStyle.duration(end - s)
    }
}

@MainActor
enum MobileThreadBAgents {
    static func status(of t: ThreadSummary) -> String {
        switch t.runState.kind {
        case "starting", "running", "compacting", "awaiting_checkpoint": return "running"
        case "awaiting_input", "awaiting_approval": return "waiting"
        case "completed": return "completed"
        case "failed", "error": return "failed"
        case "cancelled": return "cancelled"
        case "interrupted": return "interrupted"
        default: return "idle"
        }
    }

    static func agent(_ item: TurnItem, store: FondationStoreViewModel) -> MobileThreadBAgent {
        let child = item.kind.childThreadId.flatMap { cid in store.shell?.activeThreads.first { $0.id == cid } }
        // The same reading as the Mac's card (FondationKit SubagentCard).
        let card = SubagentCard(item, child: child)
        let remote = MobileThreadBRemoteAgents.shared.remote(threadId: item.threadId, childThreadId: item.kind.childThreadId)
        return MobileThreadBAgent(id: item.id, childThreadId: card.childThreadId, title: card.title, status: status(of: card.state),
                                  provider: child?.providerInstanceId, startedAtMs: card.startedAtMs, completedAtMs: card.endedAtMs,
                                  linkedEnvironmentId: remote?.environmentId, linkedLabel: remote?.label, cardNote: card.note,
                                  // An agent on another machine is that machine's to change.
                                  canPromote: card.canPromote && remote == nil, canRetry: card.canRetry && remote == nil, canStop: card.canStop && remote == nil)
    }

    static func status(of state: AgentRunState) -> String {
        switch state {
        case .working: return "running"
        case .waiting: return "waiting"
        case .completed: return "completed"
        case .failed: return "failed"
        case .stopped: return "cancelled"
        case .queued: return "waiting_to_start"
        case .waitingForSlot: return "waiting_for_slot"
        case .paused: return "paused"
        case .idle: return "idle"
        }
    }

    static func agents(of threadId: String, store: FondationStoreViewModel) -> [MobileThreadBAgent] {
        guard let page = store.currentPage, page.thread.id == threadId else { return [] }
        return page.items.filter { $0.kind.type == "subagent" }.map { agent($0, store: store) }
    }

    /// Fold chip text (ThreadFeed agentsLabel).
    static func chipLabel(total: Int, active: Int) -> String? {
        guard total > 0 else { return nil }
        if active > 0 { return active == 1 ? "1 active agent" : "\(active) active agents" }
        return total == 1 ? "1 agent" : "\(total) agents"
    }

    /// subagentGroupSummary label (toggle accessibility value).
    static func summary(_ agents: [MobileThreadBAgent]) -> String {
        let active = agents.filter(\.live).count
        return active > 0 ? "\(active) of \(agents.count) agents working" : "\(agents.count) agents"
    }

    /// Test hook: -FONDATION_TEST_STOP_FAIL 1 makes Stop fail (shows the alert).
    static var forceStopFailure: Bool { UserDefaults.standard.string(forKey: "FONDATION_TEST_STOP_FAIL") == "1" }

    static func dispatch(_ store: FondationStoreViewModel, _ command: [String: Any]) async -> Bool {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["idempotency_key": "k_\(UUID().uuidString)", "command": command])
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req) else { return false }
        return ((resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) }) ?? false
    }
}

/// useSubagentStop: confirm, stop (cancel_run on the child thread), alert on failure.
struct MobileThreadBStopButton: View {
    let store: FondationStoreViewModel
    let agent: MobileThreadBAgent
    @State private var phase = 0 // 0 idle, 1 confirming, 2 stopping
    @State private var failed = false

    var body: some View {
        Button { if phase == 0 { phase = 1 } } label: {
            Image(systemName: "stop.circle").glyphFont(18).foregroundStyle(MStyle.muted)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .disabled(phase != 0)
        .accessibilityLabel(phase == 2 ? "Stopping agent \(agent.title)" : "Stop agent \(agent.title)")
        .alert("Stop agent?", isPresented: Binding(get: { phase == 1 }, set: { if !$0 && phase == 1 { phase = 0 } })) {
            Button("Cancel", role: .cancel) { phase = 0 }
            Button("Stop", role: .destructive) { stop() }
        } message: {
            Text("Stop \(agent.title)?")
        }
        .alert("Could not stop agent", isPresented: $failed) { Button("OK", role: .cancel) {} }
    }

    private func stop() {
        phase = 2
        Task { @MainActor in
            var ok = false
            if let cid = agent.childThreadId, !MobileThreadBAgents.forceStopFailure {
                ok = await MobileThreadBAgents.dispatch(store, ["type": "cancel_run", "thread_id": cid, "reason": "user_stop"])
            }
            phase = 0
            if !ok { failed = true }
        }
    }
}

/// Long press on an agent: Stop, Retry, Open as Chat and Copy, as on the Mac's card (#12).
private struct MobileThreadBAgentMenu: ViewModifier {
    let store: FondationStoreViewModel
    let agent: MobileThreadBAgent

    func body(content: Content) -> some View {
        content.contextMenu {
            SubagentCardActions(childThreadId: agent.childThreadId, canPromote: agent.canPromote, canRetry: agent.canRetry, canStop: agent.canStop,
                                copyText: "Subagent · \(agent.title)", store: store)
        }
    }
}

/// Status dot (SubagentStatusDot).
private struct MobileThreadBDot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true) }
}

/// thread-subagent-group: the subagent cards of a turn, all that have not ended, the failed ones and two others.
struct MobileThreadBSubagentGroup: View {
    let store: FondationStoreViewModel
    let items: [TurnItem]
    let embedded: Bool
    @State private var showAll = false

    var body: some View {
        let agents = items.map { MobileThreadBAgents.agent($0, store: store) }
        let group = SubagentGroup.shown(agents.map { AgentRunState(cardStatus: $0.status) }, all: showAll)
        let shown = group.indices.map { agents[$0] }
        TimelineView(.periodic(from: .now, by: agents.contains(where: \.live) ? 1 : 3600)) { ctx in
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { a in row(a, now: ctx.date) }
                if group.more > 0 {
                    Button { showAll.toggle() } label: {
                        Text(showAll ? "Show less" : "Show \(group.more) more")
                            .textFont(14).foregroundStyle(MStyle.muted)
                            .frame(minHeight: 44).padding(.leading, 32)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(MobileThreadBAgents.summary(agents))
                    .accessibilityAddTraits(showAll ? .isSelected : [])
                }
            }
        }
        // [threads-B] tasks delegated to a linked machine.
        .task(id: items.first?.threadId) {
            guard let tid = items.first?.threadId else { return }
            while !Task.isCancelled {
                await MobileThreadBRemoteAgents.shared.refresh(store: store, threadId: tid)
                try? await Task.sleep(for: .seconds(agents.contains(where: \.live) ? 2 : 10))
            }
        }
    }

    private func row(_ a: MobileThreadBAgent, now: Date) -> some View {
        Button {
            if let cid = a.childThreadId, let env = a.linkedEnvironmentId {
                NotificationCenter.default.post(name: .timelineOpenLinkedThread, object: nil,
                                                userInfo: ["environmentId": env, "threadId": cid, "title": a.title])
            } else if let cid = a.childThreadId { MobileSubagents.open(cid, store: store, embedded: embedded) }
        } label: {
            // Title, then one status line with the live time; no spinner (#17).
            AgentRunRow(title: a.title, state: AgentRunState(cardStatus: a.status), startedAt: a.startDate,
                        endedAt: a.endDate, note: a.note) {
                if let p = a.provider { MobileProviderLogo(provider: p, size: 16).opacity(0.8) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(a.childThreadId == nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(a.childThreadId == nil ? "Provider-managed agent"
            : a.linkedLabel.map { "Opens a read-only view of this agent's chat on \($0)" } ?? "Opens this agent's chat")
        .accessibilityAddTraits(a.childThreadId == nil ? [] : .isLink)
        .modifier(MobileThreadBAgentMenu(store: store, agent: a))
    }
}

/// "8 agents >", whole at every text size.
struct MobileThreadBAgentsLabel: View {
    let text: String

    var body: some View {
        HStack(spacing: 4) {
            Text(text).textFont(14, weight: .medium).foregroundStyle(MStyle.muted).textLines(1)
            Image(systemName: "chevron.right").glyphFont(12).foregroundStyle(MStyle.chevron)
        }
    }
}

/// Run fold chip "N agents >" (ThreadFeed agentsLabel), opens the Agents sheet.
struct MobileThreadBAgentsChip: View {
    let store: FondationStoreViewModel
    let threadId: String
    let embedded: Bool
    @State private var open = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let agents = MobileThreadBAgents.agents(of: threadId, store: store)
        let members = MobileThreadBWorkflows.workflows(of: threadId, store: store).flatMap { w in
            ((w.kind.workflow?.phases.flatMap(\.members) ?? []) + (w.kind.workflow?.unphasedMembers ?? [])).map { MobileThreadBWorkflows.member($0, store: store) }
        }
        if let label = MobileThreadBAgents.chipLabel(total: agents.count + members.count,
                                                     active: agents.filter(\.live).count + members.filter { $0.status == "running" }.count) {
            Button { open = true } label: {
                MobileThreadBAgentsLabel(text: label)
                    // Under the header at the accessibility text sizes, at its left edge.
                    .frame(minHeight: 44).padding(.leading, typeSize.isAccessibilitySize ? 0 : 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open agents, \(label)")
            .accessibilityHint("Opens this turn's subagents")
            .sheet(isPresented: $open) {
                MobileThreadBAgentsSheet(store: store, threadId: threadId) { cid in
                    open = false
                    MobileSubagents.open(cid, store: store, embedded: embedded)
                }
                .presentationDetents([.medium, .large])
            }
        }
    }
}

/// ThreadAgentsSheet: "Agents", "N running", one row per subagent card, Stop on those that have not ended.
struct MobileThreadBAgentsSheet: View {
    let store: FondationStoreViewModel
    let threadId: String
    let onOpen: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private func runningWorkflowMembers(_ workflows: [TurnItem]) -> Int {
        var count = 0
        for w in workflows {
            guard let wf = w.kind.workflow else { continue }
            let members = wf.phases.flatMap(\.members) + wf.unphasedMembers
            for m in members where MobileThreadBWorkflows.member(m, store: store).status == "running" {
                count += 1
            }
        }
        return count
    }

    var body: some View {
        let agents = MobileThreadBAgents.agents(of: threadId, store: store)
        let workflows = MobileThreadBWorkflows.workflows(of: threadId, store: store)
        let running = agents.filter(\.live).count + runningWorkflowMembers(workflows)
        NavigationStack {
            ScrollView {
                ForEach(workflows) { w in
                    MobileThreadBWorkflowCard(store: store, item: w, onOpen: onOpen).padding(.horizontal, 20).padding(.top, 8)
                }
                if agents.isEmpty && workflows.isEmpty {
                    FEmptyState("No agents yet", systemImage: "person.2").padding(.top, 24)
                } else {
                    TimelineView(.periodic(from: .now, by: running > 0 ? 1 : 3600)) { ctx in
                        VStack(spacing: 0) {
                            ForEach(Array(agents.enumerated()), id: \.element.id) { i, a in
                                if i > 0 { Rectangle().fill(MStyle.border).frame(height: 0.5) }
                                row(a, now: ctx.date)
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MStyle.groupedCard))
                    }
                    .padding(.horizontal, 20).padding(.top, 8)
                }
            }
            .navigationTitle("Agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if running > 0 {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 0) {
                            Text("Agents").textFont(17, weight: .semibold)
                            Text(running == 1 ? "1 running" : "\(running) running").textFont(12).foregroundStyle(MStyle.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
        .mobileColorScheme()
    }

    /// Branche du fil enfant quand elle diffère de celle du fil parent.
    private func childBranch(_ a: MobileThreadBAgent) -> String? {
        let threads = store.shell?.activeThreads ?? []
        guard let cid = a.childThreadId, let b = threads.first(where: { $0.id == cid })?.branch, !b.isEmpty else { return nil }
        return b == threads.first(where: { $0.id == threadId })?.branch ? nil : b
    }

    private func row(_ a: MobileThreadBAgent, now: Date) -> some View {
        HStack(spacing: 10) {
            Button { if let cid = a.childThreadId { onOpen(cid) } } label: {
                VStack(alignment: .leading, spacing: 0) {
                    AgentRunRow(title: a.title, state: AgentRunState(cardStatus: a.status), startedAt: a.startDate,
                                endedAt: a.endDate, note: a.note)
                    // [w4] Branche du fil de l'agent (champ « Branch »).
                    if let branch = childBranch(a) {
                        HStack(spacing: 4) {
                            Text("Branch").foregroundStyle(MStyle.muted)
                            Text(branch).textFont(13, design: .monospaced).foregroundStyle(MStyle.fg).lineLimit(1).truncationMode(.middle)
                        }
                        .textFont(13)
                        .padding(.leading, 30).padding(.bottom, 8)
                    }
                }
                .padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(a.childThreadId == nil)
            .accessibilityElement(children: .combine)
            .accessibilityHint(a.childThreadId == nil ? "Provider-managed agent. Its work appears in the transcript." : "Opens this agent's chat")
            .modifier(MobileThreadBAgentMenu(store: store, agent: a))
            if a.live || a.canStop, a.childThreadId != nil { MobileThreadBStopButton(store: store, agent: a) }
        }
        .padding(.horizontal, 14)
    }
}

// MARK: - NativeChildWorkSheet

struct MobileThreadBNativeChildWork: Decodable {
    struct ToolCall: Decodable { let name: String; let input: String }
    struct Step: Decodable {
        let index: Int
        let type: String
        let status: String?
        let text: String?
        let toolCalls: [ToolCall]
        enum CodingKeys: String, CodingKey { case index, type, status, text, toolCalls = "tool_calls" }
    }
    struct Child: Decodable, Identifiable {
        let conversationId: String
        let role: String
        let prompt: String
        let truncated: Bool
        let steps: [Step]?
        var id: String { conversationId }
        enum CodingKeys: String, CodingKey { case conversationId = "conversation_id", role, prompt, truncated, steps }
    }
    let children: [Child]
}

struct MobileThreadBNativeChildWorkSheet: View {
    let store: FondationStoreViewModel
    let threadId: String
    @Environment(\.dismiss) private var dismiss
    @State private var children: [MobileThreadBNativeChildWork.Child]?
    @State private var error: String?
    @State private var pending = false

    private static func stepLabel(_ t: String) -> String {
        let w = t.lowercased().replacingOccurrences(of: "_", with: " ")
        return w.prefix(1).uppercased() + w.dropFirst()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Read only. These subagents cannot take messages.").textFont(12).foregroundStyle(MStyle.muted)
                    if let error {
                        Text(error).textFont(14).foregroundStyle(MStyle.danger).textSelection(.enabled)
                    } else if let children {
                        if children.isEmpty {
                            Text("The provider has no record of which subagents this call started.")
                                .textFont(14).foregroundStyle(MStyle.muted)
                        }
                        ForEach(children) { child($0) }
                    } else {
                        Text("Loading…").textFont(14).foregroundStyle(MStyle.muted)
                    }
                    HStack {
                        Spacer()
                        Button { Task { await load() } } label: {
                            Text("Refresh").textFont(14, weight: .medium).foregroundStyle(MStyle.fg)
                                .padding(.horizontal, 16).frame(minHeight: 40)
                                .background(Capsule().fill(MStyle.overlay.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                        .disabled(pending)
                    }
                }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
            }
            .navigationTitle("Subagent work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
        .mobileColorScheme()
        .task { await load() }
    }

    private func child(_ c: MobileThreadBNativeChildWork.Child) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(c.role.isEmpty ? "Subagent" : c.role).textFont(14, weight: .bold).foregroundStyle(MStyle.fg)
            Text(c.prompt).textFont(14).foregroundStyle(MStyle.muted).textSelection(.enabled)
            if c.truncated { Text("Earlier steps are not shown.").textFont(12).foregroundStyle(MStyle.muted) }
            if let steps = c.steps {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(steps, id: \.index) { s in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(Self.stepLabel(s.type) + (s.status.map { $0 != "DONE" ? " · " + Self.stepLabel($0) : "" } ?? ""))
                                .textFont(12, weight: .bold).foregroundStyle(MStyle.muted)
                            if !s.toolCalls.isEmpty {
                                Text(s.toolCalls.map { "\($0.name) \($0.input)" }.joined(separator: "\n"))
                                    .textFont(12, design: .monospaced).foregroundStyle(MStyle.fg).textSelection(.enabled)
                            }
                            if let t = s.text {
                                Text(t).textFont(12, design: .monospaced).foregroundStyle(MStyle.fg).textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(MStyle.border).frame(width: 1) }
            } else {
                Text("No transcript yet.").textFont(12).foregroundStyle(MStyle.muted)
            }
        }
    }

    private func load() async {
        pending = true
        defer { pending = false }
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/native-child-work")
        do {
            let (data, resp) = try await DaemonClient.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                error = String(data: data, encoding: .utf8) ?? "The host did not answer."
                return
            }
            children = try JSONDecoder().decode(MobileThreadBNativeChildWork.self, from: data).children
            error = nil
        } catch {
            self.error = FondationErrorText.describe(error)
        }
    }
}
