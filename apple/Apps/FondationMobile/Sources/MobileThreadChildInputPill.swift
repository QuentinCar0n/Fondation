import SwiftUI
import FondationKit

/// T3 ThreadDetailScreen floating status "child-input": a side chat or subagent of this thread waits
/// for an approval or an answer. The pill names it ("Side chat needs approval", "2 subagents need
/// input"), reads "Open approval from <title>" / "Open question from <title>" to VoiceOver and opens
/// the first waiting child thread.
struct MobileThreadChildInputPill: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let threadId: String

    static func waiting(_ threads: [ThreadSummary], parent: String) -> [ThreadSummary] {
        threads.filter { $0.parentThreadId == parent && ($0.pendingApprovals > 0 || $0.runState.isAwaitingInput) }
    }

    /// childThreadInputsTitle (client-runtime threadShell.ts).
    static func title(_ children: [ThreadSummary]) -> String {
        let approvals = children.filter { $0.pendingApprovals > 0 }.count
        let need = approvals == 0 ? "input" : approvals == children.count ? "approval" : "you"
        let side = children.filter { $0.isSideChat == true }.count
        let kind = side == children.count ? "side chat" : side == 0 ? "subagent" : "thread"
        let verb = need == "you" ? "you" : need
        if children.count == 1 {
            let k = kind == "side chat" ? "Side chat" : "Subagent"
            return "\(k) needs \(verb)"
        }
        return "\(children.count) \(kind)s need \(verb)"
    }

    var body: some View {
        let children = Self.waiting(store.shell?.activeThreads ?? [], parent: threadId)
        if let first = children.first {
            Button {
                NotificationCenter.default.post(name: .mobileOpenThreadFromIssue, object: first.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: first.pendingApprovals > 0 ? "checkmark.shield" : "questionmark.bubble")
                        .font(.system(size: 13)).foregroundStyle(FondationPalette.amber)
                    Text(Self.title(children))
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).frame(height: 44)
                .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(first.pendingApprovals > 0 ? "Open approval from \(first.title)" : "Open question from \(first.title)")
        }
    }
}

/// Threads whose workspace folder is gone (set by the timeline's MissingWorkspaceCard check). T3 blocks
/// the composer's send with "Workspace folder missing" for them, unless a queued message is edited.
@MainActor
@Observable
final class MobileThreadMissingWorkspaces {
    static let shared = MobileThreadMissingWorkspaces()
    var ids: Set<String> = []
}
