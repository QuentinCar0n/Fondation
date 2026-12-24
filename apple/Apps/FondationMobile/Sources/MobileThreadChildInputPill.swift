import SwiftUI
import FondationKit

/// ThreadDetailScreen floating status "child-input": a side chat or subagent of this thread waits
/// for an approval or an answer. The pill names it ("Side chat needs approval", "Subagent has a
/// question", ChildWaitingWords.swift), adds "Open approval from <title>" / "Open question from
/// <title>" for VoiceOver and opens the first waiting child thread. It is not there while the card of
/// that same request is on screen, as the banner of the Mac.
struct MobileThreadChildInputPill: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let threadId: String

    static func waiting(_ threads: [ThreadSummary], parent: String) -> [ThreadSummary] {
        threads.filter { $0.parentThreadId == parent && $0.waitsOnAnswer }
    }

    var body: some View {
        let children = Self.waiting(store.shell?.activeThreads ?? [], parent: threadId)
            .filter { !ChildRequestsInline.shared.isShown($0.id, in: threadId) }
        if let first = children.first {
            Button {
                MobileSubagents.openWaiting(first.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: first.waitsOnApproval ? "checkmark.shield" : ChildWaitingWords.questionSymbol)
                        .glyphFont(13).foregroundStyle(FondationPalette.amber)
                    Text(ChildWaitingWords.title(children))
                        .textFont(12, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                    Image(systemName: "chevron.right").glyphFont(11, weight: .semibold).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(ChildWaitingWords.title(children)). \(ChildWaitingWords.action(first)) from \(first.title)")
        }
    }
}

/// Threads whose workspace folder is gone (set by the timeline's MissingWorkspaceCard check). The app blocks
/// the composer's send with "Workspace folder missing" for them, unless a queued message is edited.
@MainActor
@Observable
final class MobileThreadMissingWorkspaces {
    static let shared = MobileThreadMissingWorkspaces()
    var ids: Set<String> = []
}
