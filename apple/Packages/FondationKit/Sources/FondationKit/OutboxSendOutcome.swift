import Foundation

/// What a device outbox does with a message after one try (D4, D5, chat reliability audit
/// 2026-12-17), from the HTTP status of the dispatch (`lastSendTurnStatus`,
/// `lastCreateThreadStatus`). A message leaves the outbox only on a 2xx, or when the host refused
/// it for good (its text then goes back to the composer): never on a lost answer or a busy host.
public enum OutboxSendOutcome: Equatable, Sendable {
    /// Taken by the host: remove it.
    case sent
    /// Refused for good (4xx): remove it and give its text back.
    case refused
    /// No answer, timeout, rate limit or server error: keep it and try again later, with the same
    /// run id and idempotency key.
    case retryLater

    public static func of(status: Int) -> OutboxSendOutcome {
        switch status {
        case 200..<300: return .sent
        case 0, 408, 425, 429, 500...: return .retryLater
        case 400..<500: return .refused
        default: return .retryLater
        }
    }
}
