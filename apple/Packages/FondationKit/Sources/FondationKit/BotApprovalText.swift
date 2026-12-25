import Foundation
import FondationWidgetCore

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

    /// Resolved card trace: "Allowed", "Allowed for this session", "Declined", "Expired" or
    /// "Stopped" ([CORE-1] words).
    public static func decisionLabel(_ decision: ApprovalDecisionValue?) -> String {
        decision?.outcomeWord ?? ApprovalWords.expired
    }
}

extension TurnItem {
    /// A request a bot made for an action on the Mac.
    var isBotRequest: Bool { kind.requestId?.hasPrefix("botreq_") == true }
}
