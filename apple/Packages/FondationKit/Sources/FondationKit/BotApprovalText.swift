import Foundation

/// Plain words for a bot's approval card: "Open com.apple.TextEdit" reads "Open TextEdit".
public enum BotApprovalText {
    /// Replaces each Apple bundle id (`com.apple.TextEdit`) with its last part (`TextEdit`).
    /// Any other bundle id stays whole: "com.evil.TextEdit" must never read as "TextEdit" on a card.
    public static func humanize(_ text: String) -> String {
        text.split(separator: " ", omittingEmptySubsequences: false)
            .map { word -> String in
                let parts = word.split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count >= 3,
                      parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }),
                      parts[0] == "com", parts[1] == "apple"
                else { return String(word) }
                return String(parts[parts.count - 1])
            }
            .joined(separator: " ")
    }

    /// True for an approval card a bot raised (its preview lives under `/api/bots/`).
    public static func isBotCard(previewPath: String?) -> Bool {
        previewPath?.hasPrefix("/api/bots/") == true
    }

    /// Resolved card trace: "Approved", "Approved for this session" or "Declined".
    public static func decisionLabel(_ decision: ApprovalDecisionValue?) -> String {
        switch decision {
        case .approveOnce: return "Approved"
        case .approveSession: return "Approved for this session"
        case .deny: return "Declined"
        case nil: return "Expired"
        }
    }
}
