//! The messages waiting behind a running turn (`FondationAPI+TurnQueue.swift`) and the retry of a
//! failed one (`FondationAPI+TurnRetry.swift`).

use serde::Deserialize;

use super::TurnAttachment;
use crate::logic::swift;

/// Who sent a message when it is not the user.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct QueuedSender {
    pub attribution: String,
    pub label: Option<String>,
    /// Thread of the sender ("Open thread").
    pub thread_id: Option<String>,
    /// Automation that sent it ("Open automation").
    pub task_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct QueuedTurn {
    pub run_id: String,
    pub text: String,
    pub attachments: Vec<TurnAttachment>,
    pub queued_at_ms: i64,
    pub sender: Option<QueuedSender>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct TurnQueue {
    pub queued: Vec<QueuedTurn>,
    /// The thread rests: "Send now" starts a turn.
    pub can_send_now: bool,
    /// A turn works: "Send now" steers it.
    pub can_promote_to_steer: bool,
    /// After a stop, a failure or a usage limit the queue waits ("Queue paused").
    #[serde(default)]
    pub is_held: bool,
}

/// The answer (200) of `GET /api/threads/{id}/queue`.
#[uniffi::export]
pub fn turn_queue(body: String) -> Option<TurnQueue> {
    serde_json::from_str(&body).ok()
}

/// What shows above a message someone else sent.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SenderPresentation {
    /// SF Symbol of the Apple apps; each app maps it to its own icon.
    pub icon: Option<String>,
    pub label: String,
}

/// `None` for the user.
#[uniffi::export]
pub fn sender_presentation(sender: QueuedSender) -> Option<SenderPresentation> {
    let label = sender.label.unwrap_or_default();
    let named = |fallback: &str| match swift::trim(&label) {
        "" => fallback.to_string(),
        n => n.to_string(),
    };
    let (icon, label) = match sender.attribution.as_str() {
        "app" => (None, "Sent by Fondation".into()),
        "agent" => (Some("bubble.left.and.bubble.right"), named("Agent")),
        "automation" => (Some("calendar.badge.clock"), named("Automation")),
        _ => return None,
    };
    Some(SenderPresentation {
        icon: icon.map(Into::into),
        label,
    })
}

/// A move of a queued message: `before_run_id` is the body of `POST .../queue/{run}/move`
/// (`None`: at the end).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QueueMove {
    /// `moveUp` or `moveDown`.
    pub id: String,
    pub title: String,
    pub before_run_id: Option<String>,
    pub enabled: bool,
}

/// None for a message alone in the queue.
#[uniffi::export]
pub fn queue_moves(run_ids: Vec<String>, index: u32) -> Vec<QueueMove> {
    let i = index as usize;
    if run_ids.len() < 2 || i >= run_ids.len() {
        return Vec::new();
    }
    vec![
        QueueMove {
            id: "moveUp".into(),
            title: "Move up".into(),
            before_run_id: i.checked_sub(1).map(|j| run_ids[j].clone()),
            enabled: i > 0,
        },
        QueueMove {
            id: "moveDown".into(),
            title: "Move down".into(),
            before_run_id: run_ids.get(i + 2).cloned(),
            enabled: i + 1 < run_ids.len(),
        },
    ]
}

/// The body of `PATCH .../queue/{run}`: the files are named by their hash, and left as they are
/// when `keep_attachments` is `None`.
#[uniffi::export]
pub fn edit_queued_turn_body(
    text: String,
    keep_attachments: Option<Vec<TurnAttachment>>,
) -> String {
    let mut body = serde_json::json!({ "text": text });
    if let Some(files) = keep_attachments {
        let hashes: Vec<String> = files.into_iter().map(|f| f.hash_blake3).collect();
        body["attachments"] = hashes.into();
    }
    body.to_string()
}

/// Every change of the queue answers 204: refresh the shell then.
#[uniffi::export]
pub fn queue_change_accepted(status: u16) -> bool {
    status == 204
}

/// Why the queue does not start again ("Resume queue"); `None` when it does.
#[uniffi::export]
pub fn queue_resume_failure(status: u16, body: String) -> Option<String> {
    if status == 204 {
        return None;
    }
    let text = swift::trim(&body);
    Some(if status == 0 || text.is_empty() {
        "Try again.".into()
    } else {
        text.into()
    })
}

/// Answer of `POST /api/threads/{id}/retry-turn`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TurnRetryOutcome {
    /// The failed turn runs again for the message already there.
    Started,
    /// Nothing to do (the last turn did not fail, or one is running).
    Refused,
    /// A daemon without the route: send the text again.
    Unsupported,
}

#[uniffi::export]
pub fn turn_retry_outcome(status: u16) -> TurnRetryOutcome {
    match status {
        200..300 => TurnRetryOutcome::Started,
        404 | 405 => TurnRetryOutcome::Unsupported,
        _ => TurnRetryOutcome::Refused,
    }
}

/// Body of the "Retry stopped" banner, for a refusal worth a word: no account to run on (422), or
/// too many tries (429). A 409 is a double tap.
#[uniffi::export]
pub fn turn_retry_refusal(status: u16, body: String) -> Option<String> {
    matches!(status, 422 | 429).then(|| crate::logic::failures::action_failure_text(status, body))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_the_daemon_queue() {
        let q = turn_queue(r#"{"queued":[{"run_id":"q1","text":"one","attachments":[],"queued_at_ms":5}],"send_now":"steer","can_send_now":false,"can_promote_to_steer":true}"#.into()).unwrap();
        assert_eq!(
            (q.queued[0].run_id.as_str(), q.queued[0].queued_at_ms),
            ("q1", 5)
        );
        assert!(q.can_promote_to_steer && !q.can_send_now && !q.is_held);
        assert_eq!(q.queued[0].sender, None);
    }

    fn moves(n: usize, index: u32) -> Vec<QueueMove> {
        queue_moves(
            ["a", "b", "c"][..n].iter().map(|s| s.to_string()).collect(),
            index,
        )
    }

    #[test]
    fn move_up_goes_before_the_previous_message() {
        let m = moves(3, 2);
        assert_eq!(
            (m[0].before_run_id.as_deref(), m[0].enabled),
            (Some("b"), true)
        );
        assert!(!m[1].enabled);
        assert!(!moves(3, 0)[0].enabled);
    }

    #[test]
    fn move_down_goes_after_the_next_message() {
        assert_eq!(moves(3, 0)[1].before_run_id.as_deref(), Some("c"));
        let m = &moves(3, 1)[1];
        assert_eq!((m.before_run_id.as_deref(), m.enabled), (None, true));
        assert!(moves(1, 0).is_empty() && moves(3, 3).is_empty());
    }

    /// Written from `QueuedSenderDTO.presentation`.
    #[test]
    fn senders_have_a_label() {
        let show = |attribution: &str, label: Option<&str>| {
            sender_presentation(QueuedSender {
                attribution: attribution.into(),
                label: label.map(Into::into),
                thread_id: None,
                task_id: None,
            })
            .map(|p| p.label)
        };
        assert_eq!(show("app", Some("x")).as_deref(), Some("Sent by Fondation"));
        assert_eq!(show("agent", Some(" Lead ")).as_deref(), Some("Lead"));
        assert_eq!(show("agent", Some("  ")).as_deref(), Some("Agent"));
        assert_eq!(show("automation", None).as_deref(), Some("Automation"));
        assert_eq!(show("user", Some("x")), None);
    }

    /// Written from `editQueuedTurn` and `resumeTurnQueue`.
    #[test]
    fn queue_calls() {
        let file = TurnAttachment {
            hash_blake3: "h".into(),
            filename: "f".into(),
            mime: "m".into(),
            size_bytes: 1,
        };
        assert_eq!(edit_queued_turn_body("t".into(), None), r#"{"text":"t"}"#);
        assert_eq!(
            edit_queued_turn_body("t".into(), Some(vec![file])),
            r#"{"attachments":["h"],"text":"t"}"#
        );
        assert!(queue_change_accepted(204) && !queue_change_accepted(200));
        let resume = |s, b: &str| queue_resume_failure(s, b.into());
        assert_eq!(resume(204, "x"), None);
        assert_eq!(resume(0, "").as_deref(), Some("Try again."));
        assert_eq!(resume(409, " Not held ").as_deref(), Some("Not held"));
    }

    #[test]
    fn retry_outcome_from_status() {
        assert_eq!(turn_retry_outcome(200), TurnRetryOutcome::Started);
        assert_eq!(turn_retry_outcome(404), TurnRetryOutcome::Unsupported);
        assert_eq!(turn_retry_outcome(409), TurnRetryOutcome::Refused);
        let say = |s| turn_retry_refusal(s, "Stopped after 5 failed attempts.".into());
        assert_eq!(
            say(429).as_deref(),
            Some("Stopped after 5 failed attempts.")
        );
        assert!(say(422).is_some());
        assert_eq!(say(409), None);
    }
}
