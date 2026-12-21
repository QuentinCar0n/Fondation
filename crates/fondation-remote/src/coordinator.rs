//! Coordinator chats (#12, `docs/specs/2026-12-21-coordinator-chat.md`), the daemon side:
//! - the report of a sub-agent's ended turn, added to its parent ([`write_report`]) and handed
//!   to the coordinator's next turn ([`take_context`]), so it knows without polling;
//! - the running turns of one provider account, at most [`MAX_TURNS_PER_ACCOUNT`] at once
//!   ([`account_slot`]).

use std::collections::HashMap;
use std::sync::{Arc, LazyLock};

use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState, TurnItemKind};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

use crate::FondationRuntime;

/// Turns one provider account runs at once, across every thread (owner decision 4).
pub const MAX_TURNS_PER_ACCOUNT: usize = 6;

/// Longest report summary (characters): the child's last answer is cut there.
pub const SUMMARY_MAX_CHARS: usize = 400;

/// Reports the coordinator has not seen yet, by parent thread.
fn pending_key(parent: &str) -> String {
    format!("coordinator_reports:{parent}")
}

/// `WriteSubagentReport`: the child's last answer, cut to a short summary, becomes a report row
/// in its parent. A coordinator parent also gets it in its next turn's prompt.
pub(crate) fn write_report(rt: &Arc<FondationRuntime>, parent: &str, child: &str, outcome: &str) {
    let state = rt.store.load_orchestrator_state().ok();
    let child_thread = state.as_ref().and_then(|s| s.threads.get(child).cloned());
    let run_id = child_thread
        .as_ref()
        .and_then(|t| fondation_orchestrator::current_run_id(&t.run_state).map(String::from))
        .unwrap_or_default();
    let summary = match child_thread.as_ref().map(|t| &t.run_state) {
        Some(RunState::Failed { message, .. }) if !message.trim().is_empty() => {
            cut(&format!("Failed: {}", message.trim()))
        }
        _ if outcome == fondation_protocol::subagent_status::CANCELLED => "Stopped.".to_string(),
        _ => last_answer(&rt.store, child)
            .map(|t| cut(&t))
            .unwrap_or_else(|| "Finished without a written answer.".into()),
    };
    let r = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("report_{child}_{run_id}"),
        command: OrchestrationCommand::AddSubagentReport {
            parent_thread_id: parent.to_string(),
            child_thread_id: child.to_string(),
            outcome: outcome.to_string(),
            summary: summary.clone(),
        },
    });
    if let Err(e) = r {
        tracing::warn!(parent_thread_id = %parent, child_thread_id = %child, error = %e, "subagent_report_failed");
        return;
    }
    let is_coordinator = state
        .as_ref()
        .and_then(|s| s.threads.get(parent))
        .is_some_and(|t| !t.mode.is_normal());
    if is_coordinator {
        let title = child_thread.map(|t| t.title).unwrap_or_default();
        let line = format!("- {title} ({child}): {outcome}. {summary}");
        let key = pending_key(parent);
        let mut list: Vec<String> = rt
            .store
            .get_kv(&key)
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        list.push(line);
        let _ = rt
            .store
            .put_kv(&key, &serde_json::json!(list), crate::now_ms());
    }
}

/// The text of the child's last final answer, if any.
fn last_answer(store: &FondationStore, child: &str) -> Option<String> {
    let page = store.get_thread_page(child, None, 40).ok()?;
    page.items.iter().rev().find_map(|i| match &i.kind {
        TurnItemKind::AssistantMessage {
            text,
            streaming: false,
        } if !text.trim().is_empty() => Some(text.trim().to_string()),
        _ => None,
    })
}

/// At most [`SUMMARY_MAX_CHARS`], ended at the last sentence that fits when there is one.
pub(crate) fn cut(text: &str) -> String {
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if text.chars().count() <= SUMMARY_MAX_CHARS {
        return text;
    }
    let head: String = text.chars().take(SUMMARY_MAX_CHARS).collect();
    match head.rfind(['.', '!', '?']) {
        Some(i) if i > SUMMARY_MAX_CHARS / 3 => head[..=i].to_string(),
        _ => format!("{}…", head.trim_end()),
    }
}

/// The reports of sub-agents that ended since the coordinator's last turn, before its prompt.
pub(crate) fn take_context(
    store: &FondationStore,
    thread_id: &str,
    context: Option<String>,
) -> Option<String> {
    let key = pending_key(thread_id);
    let Some(list) = store
        .get_kv(&key)
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value::<Vec<String>>(v).ok())
    else {
        return context;
    };
    let _ = store.delete_kv(&key);
    if list.is_empty() {
        return context;
    }
    let reports = format!(
        "Sub-agents that finished since your last turn:\n{}",
        list.join("\n")
    );
    Some(match context {
        Some(c) => format!("{reports}\n\n---\n\n{c}"),
        None => format!("{reports}\n\n---\nNew message:"),
    })
}

static ACCOUNT_SLOTS: LazyLock<Mutex<HashMap<String, Arc<Semaphore>>>> =
    LazyLock::new(Default::default);

/// One of the account's running-turn slots, held for the whole turn. A turn past the limit
/// waits here for a slot (owner decision 4).
pub(crate) async fn account_slot(provider_instance_id: &str) -> Option<OwnedSemaphorePermit> {
    let sem = ACCOUNT_SLOTS
        .lock()
        .entry(provider_instance_id.to_string())
        .or_insert_with(|| Arc::new(Semaphore::new(MAX_TURNS_PER_ACCOUNT)))
        .clone();
    if sem.available_permits() == 0 {
        tracing::info!(provider = %provider_instance_id, "provider_turn_waits_for_account_slot");
    }
    sem.acquire_owned().await.ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_long_answer_is_cut_at_a_sentence() {
        let short = "All 12 tests pass.";
        assert_eq!(cut(short), short);
        let first = format!("{}.", "Word ".repeat(40).trim());
        let long = format!("{first} {}", "x".repeat(500));
        assert_eq!(cut(&long), first, "ends at the last sentence that fits");
        let one = "y".repeat(600);
        let c = cut(&one);
        assert!(c.ends_with('…'));
        assert_eq!(c.chars().count(), SUMMARY_MAX_CHARS + 1);
    }

    #[test]
    fn reports_reach_the_next_turn_once() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        store
            .put_kv(
                &pending_key("t1"),
                &serde_json::json!(["- Fix tests (c1): completed. Done."]),
                0,
            )
            .unwrap();
        let ctx = take_context(&store, "t1", None).unwrap();
        assert!(ctx.starts_with("Sub-agents that finished since your last turn:"));
        assert!(ctx.contains("Fix tests (c1): completed. Done."));
        assert_eq!(take_context(&store, "t1", None), None, "taken once");
        assert_eq!(
            take_context(&store, "t1", Some("replay".into())).as_deref(),
            Some("replay")
        );
    }

    #[tokio::test]
    async fn an_account_runs_at_most_six_turns() {
        let mut held = Vec::new();
        for _ in 0..MAX_TURNS_PER_ACCOUNT {
            held.push(account_slot("test-acct-six").await.unwrap());
        }
        let seventh = tokio::time::timeout(
            std::time::Duration::from_millis(50),
            account_slot("test-acct-six"),
        )
        .await;
        assert!(seventh.is_err(), "the seventh turn waits");
        held.pop();
        assert!(account_slot("test-acct-six").await.is_some());
        // Another account is not held by the first.
        assert!(account_slot("test-acct-other").await.is_some());
    }
}
