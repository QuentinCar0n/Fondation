import FondationKit
import SwiftUI
import UIKit

// [threads-B] T3 iOS subagent surfaces of a thread:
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
    /// Linked machine that runs it (task delegated there), T3 subagentThreadTarget `linked`.
    var linkedEnvironmentId: String? = nil
    var linkedLabel: String? = nil

    var live: Bool { status == "running" || status == "pending" }
    var statusLabel: String {
        switch status {
        case "pending", "running": return "Working"
        case "waiting": return "Waiting"
        case "idle": return "Idle"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        default: return "Interrupted"
        }
    }
    var tone: Color {
        if live { return T3M.primary }
        if status == "completed" { return T3.hex(0x22C55E) }
        if status == "failed" { return T3M.danger }
        return T3M.muted
    }
    func elapsed(now: Date) -> String? {
        guard let s = startedAtMs else { return nil }
        let end = live ? Int64(now.timeIntervalSince1970 * 1000) : (completedAtMs ?? 0)
        guard end > s else { return nil }
        return T3.duration(end - s)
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

    /// Display title: "[role] prompt" child titles lose the role prefix (formatSubagentDisplayTitle).
    static func title(_ raw: String?, role: String?) -> String {
        var t = (raw ?? "").trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("["), let close = t.firstIndex(of: "]") {
            t = String(t[t.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        if !t.isEmpty { return t }
        let r = (role ?? "").trimmingCharacters(in: .whitespaces)
        return r.isEmpty ? "Subagent" : r
    }

    static func agent(_ item: TurnItem, store: FondationStoreViewModel) -> MobileThreadBAgent {
        let child = item.kind.childThreadId.flatMap { cid in store.shell?.activeThreads.first { $0.id == cid } }
        let status = child.map(status(of:)) ?? (item.kind.status ?? "running")
        let started = child?.runState.startedAtMs ?? item.createdAtMs
        var completed: Int64? = nil
        if let c = child, let d = c.runState.durationMs, let s = c.runState.startedAtMs { completed = s + Int64(d) }
        else if child == nil, status != "running" { completed = item.updatedAtMs > item.createdAtMs ? item.updatedAtMs : nil }
        let remote = MobileThreadBRemoteAgents.shared.remote(threadId: item.threadId, childThreadId: item.kind.childThreadId)
        return MobileThreadBAgent(id: item.id, childThreadId: item.kind.childThreadId,
                                  title: title(child?.title, role: item.kind.role), status: status,
                                  provider: child?.providerInstanceId, startedAtMs: started, completedAtMs: completed,
                                  linkedEnvironmentId: remote?.environmentId, linkedLabel: remote?.label)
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

    /// Test hook: -FONDATION_TEST_STOP_FAIL 1 makes Stop fail (shows the T3 alert).
    static var forceStopFailure: Bool { UserDefaults.standard.string(forKey: "FONDATION_TEST_STOP_FAIL") == "1" }

    static func dispatch(_ store: FondationStoreViewModel, _ command: [String: Any]) async -> Bool {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["idempotency_key": "k_\(UUID().uuidString)", "command": command])
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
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
            Image(systemName: "stop.circle").font(.system(size: 18)).foregroundStyle(T3M.muted)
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

/// Status dot (SubagentStatusDot).
private struct MobileThreadBDot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true) }
}

/// thread-subagent-group: the subagent cards of a turn, first two routine ones plus failed/waiting.
struct MobileThreadBSubagentGroup: View {
    let store: FondationStoreViewModel
    let items: [TurnItem]
    let embedded: Bool
    @State private var showAll = false

    var body: some View {
        let agents = items.map { MobileThreadBAgents.agent($0, store: store) }
        let always = agents.filter { $0.status == "failed" || $0.status == "waiting" }
        let routine = agents.filter { $0.live } + agents.filter { !$0.live && $0.status != "failed" && $0.status != "waiting" }
        let shownIds = Set(always.map(\.id) + (showAll ? routine : Array(routine.prefix(2))).map(\.id))
        let shown = agents.filter { shownIds.contains($0.id) }
        TimelineView(.periodic(from: .now, by: agents.contains(where: \.live) ? 1 : 3600)) { ctx in
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { a in row(a, now: ctx.date) }
                if routine.count > 2 {
                    Button { showAll.toggle() } label: {
                        Text(showAll ? "Show less" : "Show \(routine.count - 2) more")
                            .font(.system(size: 14)).foregroundStyle(T3M.muted)
                            .frame(minHeight: 44).padding(.leading, 32)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(MobileThreadBAgents.summary(agents))
                    .accessibilityAddTraits(showAll ? .isSelected : [])
                }
            }
        }
        // [threads-B] tasks delegated to a linked machine (T3 useLinkedThreadReach).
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
            HStack(spacing: 8) {
                Group {
                    if let p = a.provider { MobileProviderLogo(provider: p, size: 16) }
                    else { Image(systemName: "person.2").font(.system(size: 13)).foregroundStyle(T3M.muted) }
                }
                .frame(width: 24)
                Text(a.title).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                Spacer(minLength: 4)
                if let e = a.elapsed(now: now) {
                    Text(e).font(.system(size: 12)).monospacedDigit().foregroundStyle(T3M.muted)
                }
                Text(a.statusLabel).font(.system(size: 12)).foregroundStyle(T3M.muted)
                // [w4] T3 SubagentRow runsOn : machine liée qui exécute l'agent.
                if let machine = a.linkedLabel {
                    Text("on \(machine)").font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                }
                MobileThreadBDot(color: a.tone)
            }
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(a.childThreadId == nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(a.childThreadId == nil ? "Provider-managed agent"
            : a.linkedLabel.map { "Opens a read-only view of this agent's thread on \($0)" } ?? "Opens this agent's thread")
        .accessibilityAddTraits(a.childThreadId == nil ? [] : .isLink)
    }
}

/// Run fold chip "N agents >" (ThreadFeed agentsLabel), opens the Agents sheet.
struct MobileThreadBAgentsChip: View {
    let store: FondationStoreViewModel
    let threadId: String
    let embedded: Bool
    @State private var open = false

    var body: some View {
        let agents = MobileThreadBAgents.agents(of: threadId, store: store)
        let members = MobileThreadBWorkflows.workflows(of: threadId, store: store).flatMap { w in
            ((w.kind.workflow?.phases.flatMap(\.members) ?? []) + (w.kind.workflow?.unphasedMembers ?? [])).map { MobileThreadBWorkflows.member($0, store: store) }
        }
        if let label = MobileThreadBAgents.chipLabel(total: agents.count + members.count,
                                                     active: agents.filter(\.live).count + members.filter { $0.status == "running" }.count) {
            Button { open = true } label: {
                HStack(spacing: 4) {
                    Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.muted).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(T3M.chevron)
                }
                .frame(minHeight: 44).padding(.leading, 8).contentShape(Rectangle())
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

/// ThreadAgentsSheet: "Agents", "N running", one row per subagent card, Stop on live ones.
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
                    Text("No agents yet").font(.system(size: 14)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity).padding(.top, 24)
                } else {
                    TimelineView(.periodic(from: .now, by: running > 0 ? 1 : 3600)) { ctx in
                        VStack(spacing: 0) {
                            ForEach(Array(agents.enumerated()), id: \.element.id) { i, a in
                                if i > 0 { Rectangle().fill(T3M.border).frame(height: 0.5) }
                                row(a, now: ctx.date)
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3M.groupedCard))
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
                            Text("Agents").font(.system(size: 17, weight: .semibold))
                            Text(running == 1 ? "1 running" : "\(running) running").font(.system(size: 12)).foregroundStyle(T3M.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
        .preferredColorScheme(.dark)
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
                HStack(spacing: 10) {
                    MobileThreadBDot(color: a.tone)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.title).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                        HStack(spacing: 4) {
                            Text(a.statusLabel)
                            if let e = a.elapsed(now: now) { Text("·").accessibilityHidden(true); Text(e).monospacedDigit() }
                            // [w4] T3 ThreadAgentsSheet runsOn.
                            if let machine = a.linkedLabel { Text("·").accessibilityHidden(true); Text("on \(machine)").lineLimit(1) }
                        }
                        .font(.system(size: 12)).foregroundStyle(T3M.muted)
                        // [w4] T3 SubagentRow : branche du fil de l'agent (champ « Branch »).
                        if let branch = childBranch(a) {
                            HStack(spacing: 4) {
                                Text("Branch").foregroundStyle(T3M.muted)
                                Text(branch).font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.fg).lineLimit(1).truncationMode(.middle)
                            }
                            .font(.system(size: 12))
                        }
                    }
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 12).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(a.childThreadId == nil)
            .accessibilityElement(children: .combine)
            .accessibilityHint(a.childThreadId == nil ? "Provider-managed agent. Its work appears in the transcript." : "Opens this agent's thread")
            if a.live, a.childThreadId != nil { MobileThreadBStopButton(store: store, agent: a) }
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
                    Text("Read only. These subagents cannot take messages.").font(.system(size: 12)).foregroundStyle(T3M.muted)
                    if let error {
                        Text(error).font(.system(size: 14)).foregroundStyle(T3M.danger).textSelection(.enabled)
                    } else if let children {
                        if children.isEmpty {
                            Text("The provider has no record of which subagents this call started.")
                                .font(.system(size: 14)).foregroundStyle(T3M.muted)
                        }
                        ForEach(children) { child($0) }
                    } else {
                        Text("Loading…").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    }
                    HStack {
                        Spacer()
                        Button { Task { await load() } } label: {
                            Text("Refresh").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                                .padding(.horizontal, 16).frame(height: 40)
                                .background(Capsule().fill(Color.white.opacity(0.08)))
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private func child(_ c: MobileThreadBNativeChildWork.Child) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(c.role.isEmpty ? "Subagent" : c.role).font(.system(size: 14, weight: .bold)).foregroundStyle(T3M.fg)
            Text(c.prompt).font(.system(size: 14)).foregroundStyle(T3M.muted).textSelection(.enabled)
            if c.truncated { Text("Earlier steps are not shown.").font(.system(size: 12)).foregroundStyle(T3M.muted) }
            if let steps = c.steps {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(steps, id: \.index) { s in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(Self.stepLabel(s.type) + (s.status.map { $0 != "DONE" ? " · " + Self.stepLabel($0) : "" } ?? ""))
                                .font(.system(size: 12, weight: .bold)).foregroundStyle(T3M.muted)
                            if !s.toolCalls.isEmpty {
                                Text(s.toolCalls.map { "\($0.name) \($0.input)" }.joined(separator: "\n"))
                                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.fg).textSelection(.enabled)
                            }
                            if let t = s.text {
                                Text(t).font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.fg).textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(T3M.border).frame(width: 1) }
            } else {
                Text("No transcript yet.").font(.system(size: 12)).foregroundStyle(T3M.muted)
            }
        }
    }

    private func load() async {
        pending = true
        defer { pending = false }
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/native-child-work")
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                error = String(data: data, encoding: .utf8) ?? "The host did not answer."
                return
            }
            children = try JSONDecoder().decode(MobileThreadBNativeChildWork.self, from: data).children
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
