// Issue #12: the words and the symbol of "a sub-agent or a side chat of this chat waits for you",
// shared by the pill of the iPhone and iPad and the banner of the Mac. The daemon counts an open
// question in `pending_approvals` too: only `waitsOnApproval` tells an approval from a question.
import Foundation

public extension ThreadSummary {
    /// An approval or a question of this chat has no answer yet.
    var waitsOnAnswer: Bool { pendingApprovals > 0 || runState.isAwaitingInput }
}

public enum ChildWaitingWords {
    /// "Subagent has a question", "2 subagents need approval", "3 threads need you" (both kinds).
    public static func title(_ children: [ThreadSummary]) -> String {
        let approvals = children.filter(\.waitsOnApproval).count
        let side = children.filter { $0.isSideChat == true }.count
        if children.count == 1 {
            return (side == 1 ? "Side chat" : "Subagent") + (approvals == 1 ? " needs approval" : " has a question")
        }
        let kind = side == children.count ? "side chats" : side == 0 ? "subagents" : "threads"
        let need = approvals == 0 ? "have questions" : approvals == children.count ? "need approval" : "need you"
        return "\(children.count) \(kind) \(need)"
    }

    /// What a tap opens.
    public static func action(_ child: ThreadSummary) -> String {
        child.waitsOnApproval ? "Open approval" : "Open question"
    }

    public static let questionSymbol = "questionmark.bubble"
}
