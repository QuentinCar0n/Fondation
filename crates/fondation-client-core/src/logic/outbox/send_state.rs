//! What a device does with a message after one try (`MessageSendState.swift`,
//! `OutboxSendOutcome.swift`).

use serde::{Deserialize, Serialize};

/// State of a message, shown in the foot of its bubble. A delivered one leaves the list.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum MessageSendState {
    /// On its way.
    Sending,
    /// Waits for the connection and goes by itself.
    Queued,
    /// The machine could not take it. Waits for Retry, Edit or Delete.
    Failed,
}

/// What to do after one try.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MessageSendOutcome {
    Delivered,
    /// No answer: it waits and goes again with the same ids.
    Queue,
    Fail,
    /// Refused for good: its text goes back to the composer ("Message not sent").
    Refuse,
}

/// What the queue does with a message after one try.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QueueOutcome {
    Sent,
    Refused,
    RetryLater,
}

/// A message leaves the outbox only on a 2xx or a definite refusal: never on a lost answer or a
/// busy machine.
pub fn queue_outcome(status: u16) -> QueueOutcome {
    match status {
        200..300 => QueueOutcome::Sent,
        408 | 425 | 429 => QueueOutcome::RetryLater,
        400..500 => QueueOutcome::Refused,
        _ => QueueOutcome::RetryLater,
    }
}

/// After a direct send. Files are not kept for an automatic retry: a lost answer then fails
/// where the user sees it.
#[uniffi::export]
pub fn message_send_outcome(status: u16, has_attachments: bool) -> MessageSendOutcome {
    match queue_outcome(status) {
        QueueOutcome::Sent => MessageSendOutcome::Delivered,
        QueueOutcome::Refused => MessageSendOutcome::Refuse,
        QueueOutcome::RetryLater if status == 0 && !has_attachments => MessageSendOutcome::Queue,
        QueueOutcome::RetryLater => MessageSendOutcome::Fail,
    }
}

impl MessageSendOutcome {
    /// `None`: the message leaves the device.
    pub fn next_state(self) -> Option<MessageSendState> {
        match self {
            MessageSendOutcome::Delivered | MessageSendOutcome::Refuse => None,
            MessageSendOutcome::Queue => Some(MessageSendState::Queued),
            MessageSendOutcome::Fail => Some(MessageSendState::Failed),
        }
    }
}

/// A send faster than this shows nothing: no flicker (ms).
pub const SENDING_LABEL_DELAY_MS: i64 = 600;

/// Foot of a bubble; `None` while a send is too young to show.
#[uniffi::export]
pub fn message_footnote(
    state: MessageSendState,
    sending_since_ms: Option<i64>,
    now_ms: i64,
) -> Option<String> {
    match state {
        MessageSendState::Sending => sending_since_ms
            .is_some_and(|t| now_ms - t >= SENDING_LABEL_DELAY_MS)
            .then(|| "Sending…".into()),
        MessageSendState::Queued => Some("Will send when connected".into()),
        MessageSendState::Failed => Some("Not sent · Tap to retry".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_outbox_keeps_a_message_until_a_two_hundred() {
        for s in [200, 204] {
            assert_eq!(queue_outcome(s), QueueOutcome::Sent);
        }
        for s in [0, 408, 425, 429, 500, 502, 503, 101, 302] {
            assert_eq!(queue_outcome(s), QueueOutcome::RetryLater, "{s}");
        }
        for s in [400, 401, 403, 404, 409, 422] {
            assert_eq!(queue_outcome(s), QueueOutcome::Refused, "{s}");
        }
    }

    /// Written from `MessageSendState.swift`.
    #[test]
    fn a_direct_send_queues_only_a_lost_answer_without_files() {
        use MessageSendOutcome::*;
        for (status, files, outcome, state) in [
            (200, true, Delivered, None),
            (409, false, Refuse, None),
            (0, false, Queue, Some(MessageSendState::Queued)),
            (0, true, Fail, Some(MessageSendState::Failed)),
            (503, false, Fail, Some(MessageSendState::Failed)),
        ] {
            let o = message_send_outcome(status, files);
            assert_eq!((o, o.next_state()), (outcome, state), "{status}");
        }
    }

    #[test]
    fn the_foot_says_the_state() {
        let foot = |s, since, now| message_footnote(s, since, now);
        assert_eq!(foot(MessageSendState::Sending, Some(0), 599), None);
        assert_eq!(
            foot(MessageSendState::Sending, Some(0), 600).as_deref(),
            Some("Sending…")
        );
        assert_eq!(
            foot(MessageSendState::Queued, None, 0).as_deref(),
            Some("Will send when connected")
        );
        assert_eq!(
            foot(MessageSendState::Failed, None, 0).as_deref(),
            Some("Not sent · Tap to retry")
        );
    }
}
