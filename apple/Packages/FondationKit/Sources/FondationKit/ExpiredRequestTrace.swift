import SwiftUI

/// The answered line of a thread's approval, with "Ask again" when the request expired: the turn
/// ended without an answer and nothing newer was sent (`ThreadSummary.requestExpired`).
struct ApprovalTraceWithRetry: View {
    @Environment(\.timelineStore) private var store
    @Environment(\.timelineCanOperateThread) private var canOperate
    let item: TurnItem
    let action: String
    let detail: String?
    var fontSize: CGFloat = 12
    @State private var asking = false

    /// What "Ask again" sends: plain words, so any agent understands them.
    static func message(for item: TurnItem) -> String {
        let command = item.kind.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base = "The approval request expired before I answered. Please ask me again."
        return command.isEmpty || item.isSecretApproval || command.count > 500 ? base : base + "\n\n`\(command)`"
    }

    private var canAskAgain: Bool {
        guard canOperate, item.kind.decision?.expired == true,
              let page = store?.currentPage, page.thread.id == item.threadId, page.thread.requestExpired == true else { return false }
        return page.items.last { $0.kind.type == "approval_request" }?.id == item.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ApprovalTraceLine(decision: item.kind.decision, action: action, detail: detail,
                              secret: item.isSecretApproval ? SecretApprovalDetail(item.kind.command) : nil,
                              requestId: item.kind.requestId, fontSize: fontSize)
            if canAskAgain {
                FErrorRetryButton("Ask again") {
                    asking = true
                    Task { @MainActor in
                        await store?.sendTurn(text: Self.message(for: item), threadId: item.threadId)
                        asking = false
                    }
                }
                .disabled(asking)
                .accessibilityIdentifier("fd.approval.askAgain")
            }
        }
    }
}
