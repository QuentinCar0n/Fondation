import Foundation

/// State of one message the user sent, shown in the foot of its bubble (design review IOS-2), like
/// Messages: sending, queued (offline outbox), failed (tap to retry). A delivered message leaves the
/// device's list and shows in the thread with its time.
public enum MessageSendState: String, Codable, Equatable, Sendable {
    /// On its way. Shown as "Sending…" only after `sendingLabelDelay`, so a fast send never flickers.
    case sending
    /// Waiting on this device for the connection ("Will send when connected"); retried by itself.
    case queued
    /// The host could not take it (server error, lost answer with files). Waits for Retry, Edit or Delete.
    case failed

    /// A send faster than this shows nothing but the delivered message.
    public static let sendingLabelDelay: TimeInterval = 0.6

    /// What to do with a message after one try, from the dispatch's HTTP status.
    public enum Outcome: Equatable, Sendable {
        /// Taken by the host: remove it from the device.
        case delivered
        /// No answer: keep it queued; the outbox retries with the same run id and key.
        case queue
        /// Shown failed on its bubble, with Retry.
        case fail
        /// Refused for good (4xx): it leaves the device, its text goes back to the composer and the
        /// refusal shows as a decision ("Message not sent").
        case refuse
    }

    /// `hasAttachments`: files are not kept for an automatic retry, so a lost answer fails visibly.
    public static func outcome(status: Int, hasAttachments: Bool) -> Outcome {
        switch OutboxSendOutcome.of(status: status) {
        case .sent: return .delivered
        case .refused: return .refuse
        case .retryLater: return status == 0 && !hasAttachments ? .queue : .fail
        }
    }

    /// Next state for an outcome, nil when the message leaves the device.
    public static func after(_ outcome: Outcome) -> MessageSendState? {
        switch outcome {
        case .delivered, .refuse: return nil
        case .queue: return .queued
        case .fail: return .failed
        }
    }

    /// Whether a sending bubble shows yet, `since` being when the send started.
    public static func showsSending(since: Date, now: Date) -> Bool {
        now.timeIntervalSince(since) >= sendingLabelDelay
    }

    /// Foot of the bubble.
    public var footnote: String {
        switch self {
        case .sending: return "Sending…"
        case .queued: return "Will send when connected"
        case .failed: return "Not sent · Tap to retry"
        }
    }

    /// The outbox sends it by itself (failed ones wait for the user, sending ones are under way).
    public var flushesAutomatically: Bool { self == .queued }
}
