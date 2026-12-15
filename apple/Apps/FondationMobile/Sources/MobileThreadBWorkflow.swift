import FondationKit
import SwiftUI

// [threads-B] T3 ThreadWorkflowGroup.tsx inside the Agents sheet: one card per workflow
// (`workflow_opening` item). Header "<name>" + status, label "<name> workflow, <status>", hints
// "Opens the current phase" / "Collapses the workflow"; phase rail chips ("1/2 Research",
// "<title> phase, working, 1/2 completed"); members of the open phase ("Opens this agent's thread",
// "No agents yet"); Stop workflow (useSubagentStop workflow variant).

struct MobileThreadBWorkflowMember: Identifiable, Equatable {
    let id: String
    let title: String
    let status: String
    let childThreadId: String?
    let threadExists: Bool
}

@MainActor
enum MobileThreadBWorkflows {
    /// Member status: the child thread's own when it ran (working or finished), else the provider's.
    static func member(_ m: WorkflowMemberDTO, store: FondationStoreViewModel) -> MobileThreadBWorkflowMember {
        let child = m.childThreadId.flatMap { cid in store.shell?.activeThreads.first { $0.id == cid } }
        var status = m.status
        if let c = child {
            let s = MobileThreadBAgents.status(of: c)
            if s != "idle" { status = s }
        }
        return MobileThreadBWorkflowMember(id: m.id, title: m.title, status: status, childThreadId: m.childThreadId, threadExists: child != nil)
    }

    static func workflows(of threadId: String, store: FondationStoreViewModel) -> [TurnItem] {
        guard let page = store.currentPage, page.thread.id == threadId else { return [] }
        return page.items.filter { $0.kind.type == "workflow_opening" && $0.kind.workflow != nil }
    }

    static func overall(_ members: [MobileThreadBWorkflowMember]) -> String {
        if members.contains(where: { $0.status == "running" || $0.status == "waiting" }) { return "running" }
        if members.contains(where: { $0.status == "failed" }) { return "failed" }
        if !members.isEmpty, members.allSatisfy({ $0.status == "completed" }) { return "completed" }
        if members.contains(where: { $0.status == "pending" }) { return "running" }
        return "cancelled"
    }

    /// Rail tone of a phase (workflowRail).
    static func tone(_ members: [MobileThreadBWorkflowMember]) -> String {
        if members.contains(where: { $0.status == "failed" }) { return "failed" }
        if members.contains(where: { $0.status == "running" || $0.status == "waiting" }) { return "working" }
        if !members.isEmpty, members.allSatisfy({ $0.status == "completed" }) { return "completed" }
        if members.allSatisfy({ $0.status == "pending" }) { return "queued" }
        return "stopped"
    }

    static func label(_ status: String) -> String {
        MobileThreadBAgent(id: "", childThreadId: nil, title: "", status: status, provider: nil, startedAtMs: nil, completedAtMs: nil).statusLabel
    }
}

struct MobileThreadBWorkflowCard: View {
    let store: FondationStoreViewModel
    let item: TurnItem
    let onOpen: (String) -> Void
    @State private var selected: Int?
    @State private var stopPhase = 0
    @State private var stopFailed = false

    var body: some View {
        let wf = item.kind.workflow!
        // A stopped driving run stops the members the provider still reported as working.
        let cancelled = store.shell?.activeThreads.first { $0.id == item.threadId }?.runState.kind == "cancelled"
        let mk: (WorkflowMemberDTO) -> MobileThreadBWorkflowMember = { dto in
            let m = MobileThreadBWorkflows.member(dto, store: store)
            guard cancelled, m.status == "running" || m.status == "pending" else { return m }
            return MobileThreadBWorkflowMember(id: m.id, title: m.title, status: "cancelled", childThreadId: m.childThreadId, threadExists: m.threadExists)
        }
        let phases: [(title: String, members: [MobileThreadBWorkflowMember])] =
            wf.phases.map { ($0.title, $0.members.map(mk)) }
            // [w4] T3 threadAgentsPresentation : « Agents » seul, « Other » après des phases.
            + (wf.unphasedMembers.isEmpty ? [] : [(wf.phases.isEmpty ? "Agents" : "Other", wf.unphasedMembers.map(mk))])
        let all = phases.flatMap(\.members)
        let status = MobileThreadBWorkflows.overall(all)
        let statusLabel = MobileThreadBWorkflows.label(status)
        let current = phases.firstIndex { MobileThreadBWorkflows.tone($0.members) == "working" } ?? 0
        let open = selected.flatMap { $0 < phases.count ? $0 : nil }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    guard !phases.isEmpty else { return }
                    selected = open == nil ? current : nil
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 15)).foregroundStyle(T3M.primary)
                        Text(wf.title).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                        Text(statusLabel).font(.system(size: 12, weight: .medium)).foregroundStyle(status == "failed" ? T3M.danger : T3M.muted)
                        Spacer(minLength: 4)
                        Image(systemName: open == nil ? "chevron.down" : "chevron.up").font(.system(size: 12)).foregroundStyle(T3M.chevron)
                    }
                    .padding(.vertical, 12).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(wf.title) workflow, \(statusLabel)")
                .accessibilityHint(open == nil ? "Opens the current phase" : "Collapses the workflow")
                .accessibilityAddTraits(open == nil ? [] : .isSelected)
                if status == "running" { stopButton(wf.title, members: all) }
            }
            .padding(.horizontal, 14)
            if !phases.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(phases.enumerated()), id: \.offset) { i, p in chip(i, p.title, p.members, selected: open == i) }
                    }
                    .padding(.leading, 40).padding(.trailing, 14).padding(.bottom, 12)
                }
            }
            if let o = open {
                let members = phases[o].members
                if members.isEmpty {
                    Rectangle().fill(T3M.border).frame(height: 0.5)
                    Text("No agents yet").font(.system(size: 13)).foregroundStyle(T3M.muted).padding(.vertical, 12).padding(.leading, 40)
                } else {
                    ForEach(members) { m in
                        Rectangle().fill(T3M.border).frame(height: 0.5)
                        memberRow(m)
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3M.groupedCard))
        .alert("Stop workflow?", isPresented: Binding(get: { stopPhase == 1 }, set: { if !$0 && stopPhase == 1 { stopPhase = 0 } })) {
            Button("Cancel", role: .cancel) { stopPhase = 0 }
            Button("Stop", role: .destructive) { stop(members: all) }
        } message: {
            Text("Every running agent in \(wf.title) stops.")
        }
        .alert("Could not stop workflow", isPresented: $stopFailed) { Button("OK", role: .cancel) {} }
    }

    private func chip(_ i: Int, _ title: String, _ members: [MobileThreadBWorkflowMember], selected: Bool) -> some View {
        let tone = MobileThreadBWorkflows.tone(members)
        let done = members.filter { $0.status == "completed" }.count
        let count = (tone == "working" || tone == "failed") ? "\(done)/\(members.count)" : nil
        let icon = ["working": "circle.dotted", "completed": "checkmark", "failed": "xmark", "stopped": "stop.fill"][tone] ?? "clock"
        return Button { self.selected = selected ? nil : i } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11))
                Text(count.map { "\($0) \(title)" } ?? title).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(selected ? T3M.fg : T3M.muted)
            .padding(.horizontal, 10).frame(height: 30)
            .background(Capsule().fill(selected ? Color.white.opacity(0.14) : Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(title) phase, \(tone), \($0) completed" } ?? "\(title) phase, \(tone)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func memberRow(_ m: MobileThreadBWorkflowMember) -> some View {
        let label = MobileThreadBWorkflows.label(m.status)
        return Button { if m.threadExists, let c = m.childThreadId { onOpen(c) } } label: {
            HStack(spacing: 10) {
                Circle().fill(m.status == "completed" ? T3.hex(0x22C55E) : m.status == "failed" ? T3M.danger : m.status == "running" ? T3M.primary : T3M.muted)
                    .frame(width: 7, height: 7)
                Text(m.title).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.muted)
                Spacer(minLength: 4)
            }
            .padding(.vertical, 11).padding(.leading, 40).padding(.trailing, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(m.title), \(label)")
        .accessibilityHint(m.threadExists ? "Opens this agent's thread" : "Its thread is not available yet")
    }

    private func stopButton(_ label: String, members: [MobileThreadBWorkflowMember]) -> some View {
        Button { if stopPhase == 0 { stopPhase = 1 } } label: {
            Image(systemName: "stop.circle").font(.system(size: 18)).foregroundStyle(T3M.muted).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .disabled(stopPhase != 0)
        .accessibilityLabel(stopPhase == 2 ? "Stopping workflow \(label)" : "Stop workflow \(label)")
    }

    /// Stops the run that drives the workflow and every working member thread.
    private func stop(members: [MobileThreadBWorkflowMember]) {
        stopPhase = 2
        Task { @MainActor in
            var ok = !MobileThreadBAgents.forceStopFailure
            if ok {
                let parent = store.shell?.activeThreads.first { $0.id == item.threadId }
                if parent?.runState.isWorking == true {
                    ok = await MobileThreadBAgents.dispatch(store, ["type": "cancel_run", "thread_id": item.threadId, "reason": "user_stop"])
                }
                for m in members where m.status == "running" {
                    if let c = m.childThreadId, store.shell?.activeThreads.first(where: { $0.id == c })?.runState.isWorking == true {
                        ok = await MobileThreadBAgents.dispatch(store, ["type": "cancel_run", "thread_id": c, "reason": "user_stop"]) && ok
                    }
                }
            }
            stopPhase = 0
            if !ok { stopFailed = true }
        }
    }
}
