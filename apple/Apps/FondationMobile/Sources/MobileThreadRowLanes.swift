import SwiftUI
import FondationKit

// Settings > Thread rows applied to the chat rows: the lines of `ThreadRowLayout`, Row height
// (rowSameHeight) and the provider style. The list model fills each row's data once
// (`MobileThreadRowLanes.fill`); the row bodies only draw it.

/// Stored Thread rows settings, decoded once per stored value.
@MainActor
enum MobileThreadRowShows {
    private static var cache: (raw: String, layout: ThreadRowLayout)?

    static func layout(_ raw: String) -> ThreadRowLayout {
        if let c = cache, c.raw == raw { return c.layout }
        let l = ThreadRowLayout.decode(raw)
        cache = (raw, l)
        return l
    }

    static var current: ThreadRowLayout { layout(UserDefaults.standard.string(forKey: MobilePref.threadRowLayout.key) ?? "") }
    static var sameHeight: Bool { UserDefaults.standard.bool(forKey: MobilePref.rowSameHeight.key) }
}

@MainActor
enum MobileThreadRowLanes {
    /// Fills the Thread rows items of one row and the lines it draws. `environment` is the machine
    /// name, shown only when this device knows several machines (T3: one environment shows none).
    static func fill(_ data: inout MobileListRowData, environment: String?, subagents: Int,
                     layout: ThreadRowLayout, sameHeight: Bool) {
        let t = data.thread
        data.branch = t.branch.flatMap { $0.isEmpty ? nil : $0 }
        data.worktree = t.worktreePath?.isEmpty == false
        data.environment = MobileEnvironmentStore.shared.saved.count > 1 ? environment : nil
        data.subagents = subagents
        let d = data
        data.lines = layout.lines(present: { present($0, d) }, sameHeight: sameHeight, needsLine: d.error != nil)
    }

    /// Whether the thread has something to show for `id`.
    static func present(_ id: String, _ d: MobileListRowData) -> Bool {
        switch id {
        case "projectIcon", "title", "time", "provider": true
        case "environment": d.environment != nil
        case "pullRequest": d.pullRequest != nil
        case "projectName": d.projectName != nil && d.thread.projectId != Project.noProjectId
        case "branch": d.branch != nil
        case "subagents": d.subagents > 0
        case "issues": !d.issues.isEmpty
        default: false
        }
    }

    /// Running subagents of each parent thread.
    static func runningChildren(_ threads: [ThreadSummary]) -> [String: Int] {
        var n: [String: Int] = [:]
        for t in threads where t.runState.isWorking { if let p = t.parentThreadId { n[p, default: 0] += 1 } }
        return n
    }
}

/// One Thread rows item of a chat row, other than the title and the time (the row draws those).
struct MobileRowLaneItem: View {
    let id: String
    let data: MobileListRowData
    /// Size of the marks: 15 on the top line, 13 on the lines under it.
    var size: CGFloat = 13
    var onOpenIssues: () -> Void = {}
    @AppStorage(MobilePref.providerStyle.key) private var providerStyle = "icon"

    var body: some View {
        let t = data.thread
        switch id {
        case "projectIcon":
            if let name = data.projectName { MobileScreensProjectIcon(projectId: t.projectId, name: name, size: size + 3) } else { NoProjectGlyph(size: size + 3) }
        case "environment":
            if let e = data.environment { label(e, "laptopcomputer") }
        case "pullRequest":
            if let pr = data.pullRequest { MobileRowPullRequestChip(number: pr, state: data.pullRequestState, projectId: t.projectId, size: size) }
        case "provider":
            HStack(spacing: 4) {
                MobileInstanceLogo(instanceId: t.providerInstanceId, size: size + 2).opacity(0.75)
                if providerStyle == "icon-name" { MobileInstanceName(instanceId: t.providerInstanceId).font(.scaled(size)).foregroundStyle(T3M.muted).lineLimit(1) }
            }
        case "projectName":
            if let n = data.projectName, t.projectId != Project.noProjectId { Text(n).font(.scaled(size)).foregroundStyle(T3M.muted).lineLimit(1) }
        case "branch":
            if let b = data.branch { label(b, data.worktree ? "folder" : "arrow.triangle.branch").truncationMode(.middle) }
        case "subagents":
            if data.subagents > 0 {
                label("\(data.subagents)", "person.2").accessibilityLabel(data.subagents == 1 ? "1 subagent running" : "\(data.subagents) subagents running")
            }
        case "issues":
            if !data.issues.isEmpty { MobileThreadAIssueChip(links: data.issues, onOpen: onOpenIssues) }
        default:
            if ThreadRowLayout.isSpacer(id) { Spacer(minLength: 0) }
        }
    }

    private func label(_ text: String, _ symbol: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.scaled(size - 2))
            Text(text).font(.scaled(size)).lineLimit(1)
        }
        .foregroundStyle(T3M.muted)
    }
}

/// Name of a daemon instance (provider account), next to its logo with "Icon and name".
struct MobileInstanceName: View {
    @Environment(\.providerMarks) private var marks
    let instanceId: String
    var body: some View { Text(marks[instanceId]?.name ?? instanceId) }
}

/// Pull request number of a row; a tap opens the pull request (T3 useOpenThreadPullRequests).
struct MobileRowPullRequestChip: View {
    let number: UInt64
    let state: String?
    let projectId: String
    var size: CGFloat = 14

    var body: some View {
        HStack(spacing: 3) {
            MobileTabGlyph.pullRequest.resizable().scaledToFit().frame(width: size - 2, height: size - 2)
            Text("\(number)").font(.scaled(size).monospacedDigit())
        }
        .foregroundStyle(state == "merged" ? T3M.indigo : state == "closed" ? T3M.danger : T3M.emerald)
        .padding(.vertical, 8).padding(.horizontal, 4)
        .contentShape(Rectangle())
        // The tap wins over the row's.
        .highPriorityGesture(TapGesture().onEnded {
            NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil, userInfo: ["number": number, "projectId": projectId])
        })
        .padding(.vertical, -8).padding(.horizontal, -4)
        .accessibilityLabel("Pull request \(number)")
    }
}
