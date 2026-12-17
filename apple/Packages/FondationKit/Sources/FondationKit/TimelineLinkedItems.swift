import SwiftUI

// T3 parity (ReadOnlyThreadTimeline): timeline items that open another thread or an automation.
// - `created_thread` (T3 `thread_created`): "Created thread · <title>" + "Open chat".
// - `workflow_opening` (T3 `workflowOpening`, component `z1`): "Workflow started", phases and
//   members ("Open <member>"), script folded behind "Show full script".
// - user message sender (T3 `senderThreadId` / `scheduledTaskId`): "Open thread" / "Open automation".
// Shared by the Mac and iOS timelines (TurnItemRow).

/// "Open automation" posts the app command `scheduledSettings` (Settings › Scheduled tasks,
/// T3 `/settings/scheduled-tasks`) on the app's `fondation.command` channel.
private let fondationCommandChannel = Notification.Name("fondation.command")

/// T3 `thread_created` row: icon, "Created thread · <title>", "Open chat" (aria "Open <title>").
public extension Notification.Name {
    /// `created_thread` sur un environnement lié : l'app ouvre le fil en lecture seule (userInfo environmentId, threadId, title).
    static let timelineOpenLinkedThread = Notification.Name("fondation.timeline.openLinkedThread")
}

struct TimelineCreatedThreadRow: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks

    /// T3 iOS thread-work-log : lien "Open thread <title>" ; Mac : "Open <title>".
    static func openLabel(_ title: String?) -> String {
        #if os(iOS)
        return "Open thread \(title ?? "Created thread")"
        #else
        return title.map { "Open \($0)" } ?? "Open created thread"
        #endif
    }

    private var title: String? {
        let t = item.kind.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.kind.sideChat == true ? "bubble.left.and.text.bubble.right" : "plus.bubble")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Group {
                if let title {
                    Text("Created thread · ").foregroundStyle(.secondary) + Text(title).foregroundStyle(.primary)
                } else {
                    Text("Created thread").foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            Spacer(minLength: 8)
            if let target = item.kind.targetThreadId {
                Button("Open chat") {
                    if let env = item.kind.environmentId {
                        // Fil d'un environnement lié : T3 LinkedThreadSheet (lecture seule via le lien).
                        NotificationCenter.default.post(name: .timelineOpenLinkedThread, object: nil,
                                                        userInfo: ["environmentId": env, "threadId": target, "title": title ?? ""])
                    } else {
                        callbacks.onOpenChildThread(target)
                    }
                }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FondationPalette.workingBlue)
                    .help(title.map { "Open \($0)" } ?? "Open created thread")
                    .accessibilityLabel(Self.openLabel(title))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

/// T3 `z1` workflow opening block.
struct WorkflowOpeningBlock: View {
    @Environment(\.colorScheme) private var scheme
    let workflow: WorkflowOpeningDTO
    let callbacks: TurnItemCallbacks

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Workflow started")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(workflow.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let d = workflow.description, !d.isEmpty {
                        Text(d).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if let a = workflow.agents, !a.isEmpty {
                    Text(a).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(workflow.phases.enumerated()), id: \.offset) { _, phase in
                if !phase.members.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(phase.title).lineLimit(1)
                            Text("\(phase.settledCount)/\(phase.members.count)").fontWeight(.regular).monospacedDigit()
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 2)
                        ForEach(phase.members) { WorkflowMemberRow(member: $0, callbacks: callbacks) }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("\(phase.title) phase")
                }
            }
            if !workflow.unphasedMembers.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(workflow.unphasedMembers) { WorkflowMemberRow(member: $0, callbacks: callbacks) }
                }
            }
            WorkflowScriptView(script: workflow.script)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workflow started: \(workflow.title)")
    }
}

/// T3 `V1` member row: status, title, progress, chevron; opens the member's thread.
private struct WorkflowMemberRow: View {
    let member: WorkflowMemberDTO
    let callbacks: TurnItemCallbacks
    @State private var hover = false

    private var detail: String? {
        let d = member.progress?.replacingOccurrences(of: "`", with: "")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return (d?.isEmpty ?? true) ? nil : d
    }

    var body: some View {
        if let cid = member.childThreadId {
            Button { callbacks.onOpenChildThread(cid) } label: { row(chevron: true) }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(member.title)")
                .accessibilityHint(member.status)
        } else {
            row(chevron: false).accessibilityElement(children: .combine)
        }
    }

    private func row(chevron: Bool) -> some View {
        HStack(spacing: 10) {
            statusIcon.frame(width: 14).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(member.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(member.status == "failed" ? FondationPalette.diffRed : .secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10))
                    .foregroundStyle(hover ? .primary : .tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(chevron && hover ? Color.primary.opacity(0.05) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }

    @ViewBuilder private var statusIcon: some View {
        switch member.status {
        case "running", "waiting":
            ProgressView().controlSize(.mini)
        case "completed":
            Image(systemName: "checkmark.circle").font(.system(size: 12)).foregroundStyle(FondationPalette.doneGreen)
        case "failed":
            Image(systemName: "xmark.circle").font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
        case "stopped":
            Image(systemName: "stop.circle").font(.system(size: 12)).foregroundStyle(.secondary)
        default:
            Image(systemName: "circle.dashed").font(.system(size: 12)).foregroundStyle(.tertiary)
        }
    }
}

/// T3 `H1`: script clipped at 176 pt with a fade, "Show full script" / "Show less".
private struct WorkflowScriptView: View {
    @Environment(\.colorScheme) private var scheme
    let script: String
    @State private var expanded = false
    @State private var height: CGFloat = 0
    private let maxCollapsed: CGFloat = 176

    private var tall: Bool { height > maxCollapsed }

    var body: some View {
        if !script.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(script)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in
                        Color.clear.onAppear { height = g.size.height }.onChange(of: g.size.height) { _, h in height = h }
                    })
                    .frame(maxHeight: tall && !expanded ? maxCollapsed : nil, alignment: .top)
                    .clipped()
                    .mask(
                        LinearGradient(stops: tall && !expanded
                                       ? [.init(color: .black, location: 0), .init(color: .black, location: 0.7), .init(color: .clear, location: 1)]
                                       : [.init(color: .black, location: 0), .init(color: .black, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    .background(FondationPalette.codeBlock(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                if tall {
                    Button(expanded ? "Show less" : "Show full script") { expanded.toggle() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .accessibilityValue(expanded ? "expanded" : "collapsed")
                }
            }
        }
    }
}

/// T3 user-message sender: label above the bubble ("Sent by Fondation", agent thread title,
/// automation title) and its link ("Open thread", "Open automation").
struct TimelineMessageSenderHeader: View {
    let sender: QueuedSenderDTO
    @Environment(\.timelineMobileActions) private var mobile

    var body: some View {
        if sender.attribution == "guest" {
            // [threads-A] T3 guestMessageStyle.tsx GuestMessageName: the guest's name where "Sent by" sits,
            // fuchsia, read as "<name> (guest)".
            let name = sender.label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Guest"
            Text(name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(red: 0.75, green: 0.15, blue: 0.83))
                .lineLimit(1)
                .padding(.trailing, 4)
                .accessibilityLabel(Text("\(name) (guest)"))
        } else if let p = sender.presentation {
            HStack(spacing: 4) {
                if let icon = p.icon { Image(systemName: icon).font(.system(size: 10)).accessibilityHidden(true) }
                Text(p.label).font(.system(size: mobile ? 10.5 : 11)).lineLimit(1)
            }
            // iPhone: quieter, the bubble below carries the message.
            .foregroundStyle(mobile ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
            .accessibilityElement(children: .combine)
        }
    }
}

struct TimelineMessageSenderLinks: View {
    let sender: QueuedSenderDTO
    let callbacks: TurnItemCallbacks

    var body: some View {
        if sender.attribution == "agent", let tid = sender.threadId {
            link("Open thread") { callbacks.onOpenChildThread(tid) }
        } else if sender.attribution == "automation", let task = sender.taskId {
            link("Open automation") {
                _ = task
                NotificationCenter.default.post(name: fondationCommandChannel, object: "scheduledSettings")
            }
        }
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .accessibilityLabel(title)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
