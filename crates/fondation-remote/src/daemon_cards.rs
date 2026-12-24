//! Cards that a tool of the daemon opens in the calling chat, and waits for: an email to send
//! (`apple_mail`), the commands of a widget (`widgets`). The answer comes back through
//! `OutboxEffect::ResolveProviderRequest` ([`resolve`]), never to the provider.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, MAIL_APPROVAL_PREFIX, OrchestrationCommand, RunState,
    TurnItem, TurnItemKind, WIDGET_APPROVAL_PREFIX,
};
use parking_lot::Mutex;
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;

use crate::{FondationRuntime, now_ms};

/// How long a card waits for an answer.
pub const APPROVAL_WAIT: Duration = Duration::from_secs(10 * 60);
/// An answer given just as the card closes reaches the call within this time.
const LAST_ANSWER: Duration = Duration::from_secs(10);

static PENDING: LazyLock<Mutex<HashMap<String, oneshot::Sender<bool>>>> =
    LazyLock::new(Default::default);

/// What a card says.
pub struct Card {
    /// Start of the request id: who asks.
    pub prefix: &'static str,
    pub title: String,
    pub detail: String,
    /// Who asks, in words, beside the title.
    pub source: &'static str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Answer {
    Allowed,
    Declined,
    /// Nobody answered in time, or the call ended.
    TimedOut,
    /// The card could not open (no running turn).
    NoCard,
}

/// Whether the answer to this request goes to [`resolve`].
pub fn is_one(request_id: &str) -> bool {
    [MAIL_APPROVAL_PREFIX, WIDGET_APPROVAL_PREFIX]
        .iter()
        .any(|p| request_id.starts_with(p))
}

/// The answer to a card. False when no call waits for it any more (timed out, daemon restarted).
pub fn resolve(request_id: &str, approved: bool) -> bool {
    match PENDING.lock().remove(request_id) {
        Some(tx) => tx.send(approved).is_ok(),
        None => false,
    }
}

fn active_run_id(state: &RunState) -> Option<String> {
    match state {
        RunState::Starting { run_id, .. }
        | RunState::Running { run_id, .. }
        | RunState::AwaitingInput { run_id, .. }
        | RunState::Compacting { run_id, .. }
        | RunState::PausedUsageLimit { run_id, .. }
        | RunState::AwaitingCheckpoint { run_id, .. } => Some(run_id.clone()),
        _ => None,
    }
}

fn open(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    request_id: &str,
    card: Card,
) -> Result<(), String> {
    let page = rt
        .store
        .get_thread_page(thread_id, None, 1)
        .map_err(|e| e.to_string())?;
    let run_id = active_run_id(&page.thread.run_state).ok_or("no_running_turn")?;
    let now = now_ms();
    let item = TurnItem {
        id: format!("itm_{request_id}"),
        thread_id: thread_id.to_string(),
        run_id: run_id.clone(),
        ordinal: rt.next_ordinal(thread_id),
        created_at_ms: now,
        updated_at_ms: now,
        kind: TurnItemKind::ApprovalRequest {
            request_id: request_id.to_string(),
            title: card.title,
            command: Some(card.detail),
            hook_digest: None,
            subagent_name: Some(card.source.into()),
            decision: None,
            preview_target: None,
            preview_path: None,
        },
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("req_{request_id}"),
        command: OrchestrationCommand::ProviderRequestOpened {
            thread_id: thread_id.to_string(),
            run_id,
            item,
        },
    })
    .map(|_| ())
}

/// Closes a card nobody answered, so it reads "Expired" and never acts later. False when the card
/// has its answer already.
fn expire(rt: &Arc<FondationRuntime>, thread_id: &str, request_id: &str) -> bool {
    let closed = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("card_close_{request_id}"),
        command: OrchestrationCommand::RespondApproval {
            thread_id: thread_id.to_string(),
            request_id: request_id.to_string(),
            decision: ApprovalDecision::Deny {
                feedback: Some("timeout".into()),
            },
        },
    });
    if let Err(e) = &closed {
        tracing::warn!(error = %e, "daemon_card_close_failed");
    }
    closed.is_ok()
}

/// Opens the standard approval card in the calling chat and waits for the person. `gone`: the
/// call ended, so the card closes.
pub async fn ask(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    card: Card,
    wait: Duration,
    gone: &CancellationToken,
) -> Answer {
    let (prefix, source) = (card.prefix, card.source);
    let request_id = format!("{prefix}{}", uuid::Uuid::new_v4().simple());
    let (tx, mut rx) = oneshot::channel();
    PENDING.lock().insert(request_id.clone(), tx);
    if let Err(e) = open(rt, thread_id, &request_id, card) {
        PENDING.lock().remove(&request_id);
        tracing::warn!(error = %e, source, "daemon_card_open_failed");
        return Answer::NoCard;
    }
    let answer = tokio::select! {
        biased;
        answer = &mut rx => Some(answer),
        () = gone.cancelled() => None,
        () = tokio::time::sleep(wait) => None,
    };
    let answer = match answer {
        Some(answer) => Some(answer),
        None if expire(rt, thread_id, &request_id) => None,
        None => tokio::time::timeout(LAST_ANSWER, rx).await.ok(),
    };
    PENDING.lock().remove(&request_id);
    let answer = match answer {
        Some(Ok(true)) => Answer::Allowed,
        Some(Ok(false) | Err(_)) => Answer::Declined,
        None => Answer::TimedOut,
    };
    tracing::info!(outcome = ?answer, source, "daemon_card_answered");
    answer
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_reaches_only_a_waiting_call() {
        let (tx, mut rx) = oneshot::channel();
        PENDING.lock().insert("mailreq_test1".into(), tx);
        assert!(resolve("mailreq_test1", true));
        assert_eq!(rx.try_recv(), Ok(true));
        assert!(!resolve("mailreq_test1", true), "answered once");
        assert!(!resolve("mailreq_unknown", false));
    }
}
