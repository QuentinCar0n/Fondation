import FondationKit

/// A message sent while an approval waits declines it with these words, as the field says ("type to
/// redirect") and as on the iPhone. Before, the daemon refused it as a second turn.
@MainActor enum ApprovalRedirect {
    static func applies(to t: ThreadSummary) -> Bool { t.waitsOnApproval && t.runState.isAwaitingInput }

    /// The answer to an approval is text only.
    static func accepts(_ attachments: [AssetRef]) -> Bool {
        guard !attachments.isEmpty else { return true }
        NoticeCenter.shared.post(AppNotice(id: "approval-feedback-files", kind: .info, title: "Remove the files to redirect",
                                           body: "An answer to an approval only takes text."))
        return false
    }
}
