import Foundation

// #2 (docs/specs/2026-12-23-secret-approval.md): a card that asks to use a saved password is an
// ordinary `approval_request`. Only the prefix of its request id tells it apart.

public enum SecretApprovalID {
    public static let prefix = "secapr_"

    public static func matches(_ requestId: String?) -> Bool { requestId?.hasPrefix(prefix) == true }

    /// The card that asks to unlock a password manager: it allows the use of nothing.
    public static func isUnlock(_ requestId: String?) -> Bool { requestId?.hasPrefix(prefix + "unlock_") == true }

    /// What an answer given outside the full card may send: once or a refusal. Anything wider is a
    /// choice for the full card, which says what it covers.
    public static func narrowed(_ scope: ApprovalScope, requestId: String?) -> ApprovalScope {
        matches(requestId) && scope.approves ? .once : scope
    }
}
