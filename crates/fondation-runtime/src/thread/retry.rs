//! "Retry" of a failed turn (`POST /api/threads/{id}/retry-turn`).
//!
//! The failure row's Retry used to send the last user message again as a new turn, so every
//! retry left one more copy of that message in the timeline (a chat whose first turn failed
//! twice showed the question three times). This endpoint runs the turn again for the message
//! already in the timeline instead: a `SendTurn` with the same text and attachments, marked
//! with [`RETRY_ATTRIBUTION`] so the orchestrator adds no user message. The failure rows stay
//! (the app folds a streak of identical failures into one row with a count).
//!
//! The idempotency key is derived from the failed run, so a double tap retries once.

use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_orchestrator::RETRY_ATTRIBUTION;
use fondation_protocol::{
    AssetRef, CommandEnvelope, OrchestrationCommand, QueuedSender, RunState, TurnItem, TurnItemKind,
};
use serde::Serialize;

use crate::CoreRuntime;

#[derive(Debug, Serialize)]
pub struct RetryAnswer {
    pub run_id: String,
}

/// Idempotency key of the retry of `failed_run_id`: one retry per failed run.
pub fn retry_key(failed_run_id: &str) -> String {
    format!("retry_turn_{failed_run_id}")
}

/// The message a retry runs again: the last user message that started a turn (not a steer,
/// not empty). A retry run adds no message, so after several retries it is still the original.
pub fn retried_message(items: &[TurnItem]) -> Option<(String, Vec<AssetRef>)> {
    items.iter().rev().find_map(|i| match &i.kind {
        TurnItemKind::UserMessage {
            text,
            attachments,
            is_steer: false,
            ..
        } if !text.trim().is_empty() || !attachments.is_empty() => {
            Some((text.clone(), attachments.clone()))
        }
        _ => None,
    })
}

/// Failed attempts of one message after which Retry stops: the first send and four retries.
pub const MAX_ATTEMPTS: usize = 5;

/// Failure codes a retry cannot fix while the thread's account is missing (issue #6: "Unknown
/// provider instance: replay" retried 18 times in a minute).
pub const NON_RETRYABLE_CODES: &[&str] = &["provider_not_found", "account_not_found"];

/// Wait before the retry that follows `failures` failed attempts: 1 s, 2 s, 4 s ... at most 30 s.
pub fn backoff_ms(failures: usize) -> i64 {
    let shift = failures.saturating_sub(1).min(5) as u32;
    (1000_i64 << shift).min(30_000)
}

/// Why a retry is refused now, or `None`. `items`: the thread's timeline. `provider_available`:
/// a turn can start on the thread's account or on the one it would fall back to.
/// - a failure retries cannot fix (no account at all): 422, once, with what to do;
/// - [`MAX_ATTEMPTS`] failures of the same message: 429, stop and say what to do;
/// - sooner than [`backoff_ms`] after the last failure: 429 with the wait.
pub fn retry_refusal(
    items: &[TurnItem],
    now_ms: i64,
    provider_available: bool,
) -> Option<(StatusCode, String)> {
    let prompt = items
        .iter()
        .rev()
        .find(|i| {
            matches!(
                &i.kind,
                TurnItemKind::UserMessage {
                    is_steer: false,
                    ..
                }
            )
        })
        .map_or(0, |i| i.ordinal);
    let failures: Vec<(&str, i64)> = items
        .iter()
        .filter(|i| i.ordinal > prompt)
        .filter_map(|i| match &i.kind {
            TurnItemKind::Error { code, .. } => Some((code.as_str(), i.created_at_ms)),
            _ => None,
        })
        .collect();
    let &(code, at) = failures.last()?;
    if NON_RETRYABLE_CODES.contains(&code) && !provider_available {
        return Some((
            StatusCode::UNPROCESSABLE_ENTITY,
            "This chat's account is not available. Choose another account or reconnect it.".into(),
        ));
    }
    if failures.len() >= MAX_ATTEMPTS {
        return Some((
            StatusCode::TOO_MANY_REQUESTS,
            format!(
                "Stopped after {} failed attempts. Choose another account or send a new message.",
                failures.len()
            ),
        ));
    }
    let wait = backoff_ms(failures.len()) - (now_ms - at);
    (wait > 0).then(|| {
        (
            StatusCode::TOO_MANY_REQUESTS,
            format!("Retrying too fast. Try again in {} s.", (wait + 999) / 1000),
        )
    })
}

/// Starts the retry of the thread's failed last turn. Errors: (status, reason).
pub fn retry(rt: &Arc<CoreRuntime>, thread_id: &str) -> Result<String, (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let thread = state.threads.get(thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))?;
    let RunState::Failed {
        run_id: failed_run, ..
    } = &thread.run_state
    else {
        return Err((
            StatusCode::CONFLICT,
            "The thread's last turn did not fail.".into(),
        ));
    };
    let items = crate::thread::timeline::load_all_items(&rt.store, thread_id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let (text, attachments) = retried_message(&items).ok_or((
        StatusCode::CONFLICT,
        "There is no message to retry.".to_string(),
    ))?;
    let provider_available = rt.providers.get(&thread.provider_instance_id).is_some()
        || crate::thread::provider_route::fallback_instance(&rt.providers, &[]).is_some();
    if let Some(refusal) = retry_refusal(&items, crate::sys::now_ms(), provider_available) {
        tracing::info!(thread_id, failed_run = %failed_run, status = refusal.0.as_u16(), "turn_retry_refused");
        return Err(refusal);
    }
    let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
    rt.dispatch(CommandEnvelope {
        idempotency_key: retry_key(failed_run),
        command: OrchestrationCommand::SendTurn {
            thread_id: thread_id.into(),
            run_id: run_id.clone(),
            text,
            attachments,
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: Some(QueuedSender {
                attribution: RETRY_ATTRIBUTION.into(),
                label: None,
                thread_id: None,
                task_id: None,
            }),
        },
    })
    .map_err(|e| (StatusCode::CONFLICT, e))?;
    tracing::info!(thread_id, failed_run = %failed_run, run_id = %run_id, "turn_retry_started");
    Ok(run_id)
}

async fn api_retry(
    State(rt): State<Arc<CoreRuntime>>,
    Path(thread_id): Path<String>,
) -> Result<Json<RetryAnswer>, (StatusCode, String)> {
    retry(&rt, &thread_id).map(|run_id| Json(RetryAnswer { run_id }))
}

pub fn turn_retry_router(rt: Arc<CoreRuntime>) -> Router {
    Router::new()
        .route("/api/threads/{thread_id}/retry-turn", post(api_retry))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Body, to_bytes};
    use axum::http::Request;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use tower::ServiceExt;

    fn runtime(dir: &std::path::Path) -> Arc<CoreRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        Arc::new(CoreRuntime::new(
            id,
            store,
            assets,
            Arc::new(ProviderRegistry::default()),
            0,
        ))
    }

    /// Commits a command without running its effects (no provider here).
    fn commit(rt: &CoreRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    fn send(run: &str, text: &str) -> OrchestrationCommand {
        OrchestrationCommand::SendTurn {
            thread_id: "t1".into(),
            run_id: run.into(),
            text: text.into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: None,
        }
    }

    fn fail(run: &str) -> OrchestrationCommand {
        OrchestrationCommand::ProviderTurnFailed {
            thread_id: "t1".into(),
            run_id: run.into(),
            code: "provider_error".into(),
            message: "Not signed in".into(),
            detail: None,
        }
    }

    fn seed(rt: &CoreRuntime) {
        commit(
            rt,
            "k1",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Chats".into(),
                root_path: "/tmp/f".into(),
            },
        );
        commit(
            rt,
            "k2",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Health · Steps".into(),
                // No such provider: the retried turn's start effect fails and the run fails again.
                provider_instance_id: "none".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
    }

    fn user_messages(rt: &CoreRuntime) -> Vec<String> {
        crate::thread::timeline::load_all_items(&rt.store, "t1")
            .unwrap()
            .into_iter()
            .filter_map(|i| match i.kind {
                TurnItemKind::UserMessage { text, .. } => Some(text),
                _ => None,
            })
            .collect()
    }

    async fn post_retry(rt: &Arc<CoreRuntime>) -> (StatusCode, serde_json::Value) {
        let req = Request::builder()
            .method("POST")
            .uri("/api/threads/t1/retry-turn")
            .body(Body::empty())
            .unwrap();
        let resp = turn_retry_router(Arc::clone(rt))
            .oneshot(req)
            .await
            .unwrap();
        let status = resp.status();
        let bytes = to_bytes(resp.into_body(), 1 << 20).await.unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null),
        )
    }

    #[test]
    fn retried_message_skips_steers_and_empty_messages() {
        let it = |ordinal: u64, text: &str, steer: bool| TurnItem {
            id: format!("itm_{ordinal}"),
            thread_id: "t1".into(),
            run_id: "r".into(),
            ordinal,
            created_at_ms: 0,
            updated_at_ms: 0,
            kind: TurnItemKind::UserMessage {
                text: text.into(),
                attachments: vec![],
                is_steer: steer,
                sender: None,
            },
        };
        let items = vec![
            it(2, "first", false),
            it(3, "steer", true),
            it(4, "  ", false),
        ];
        assert_eq!(retried_message(&items).unwrap().0, "first");
        assert!(retried_message(&[]).is_none());
    }

    /// The reported bug: a failed first turn, "Retry" tapped. The timeline keeps one copy of
    /// the user's message, and a second retry (after another failure) still adds none.
    #[tokio::test]
    async fn retry_runs_the_failed_turn_again_without_a_second_user_message() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        commit(&rt, "s1", send("r1", "Look at my steps"));
        commit(&rt, "f1", fail("r1"));
        assert_eq!(user_messages(&rt), vec!["Look at my steps"]);

        let (status, body) = post_retry(&rt).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let run2 = body["run_id"].as_str().unwrap().to_string();
        assert_eq!(user_messages(&rt), vec!["Look at my steps"]);
        let st = rt.store.load_orchestrator_state().unwrap();
        let rs = &st.threads["t1"].run_state;
        assert!(
            matches!(rs, RunState::Starting { run_id, .. } | RunState::Failed { run_id, .. } if *run_id == run2),
            "the retry run started: {rs:?}"
        );

        // The retry fails too (no provider), then a second Retry: still one message.
        if !matches!(rs, RunState::Failed { .. }) {
            commit(&rt, "f2", fail(&run2));
        }
        let (status, _) = post_retry(&rt).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(user_messages(&rt), vec!["Look at my steps"]);
    }

    fn item(ordinal: u64, at: i64, kind: TurnItemKind) -> TurnItem {
        TurnItem {
            id: format!("itm_{ordinal}"),
            thread_id: "t1".into(),
            run_id: format!("r{ordinal}"),
            ordinal,
            created_at_ms: at,
            updated_at_ms: at,
            kind,
        }
    }

    fn user(ordinal: u64) -> TurnItem {
        item(
            ordinal,
            0,
            TurnItemKind::UserMessage {
                text: "Show the plan".into(),
                attachments: vec![],
                is_steer: false,
                sender: None,
            },
        )
    }

    fn error(ordinal: u64, at: i64, code: &str) -> TurnItem {
        item(
            ordinal,
            at,
            TurnItemKind::Error {
                code: code.into(),
                message: "Unknown provider instance: replay".into(),
                detail: None,
                provider_instance_id: None,
                reset_at_ms: None,
                verification_url: None,
            },
        )
    }

    #[test]
    fn retries_back_off_then_stop_after_five_attempts() {
        assert_eq!(
            [1, 2, 3, 4, 5, 9].map(backoff_ms),
            [1000, 2000, 4000, 8000, 16000, 30000]
        );
        let mut items = vec![user(2), error(3, 10_000, "provider_error")];
        assert_eq!(
            retry_refusal(&items, 10_500, true).map(|r| r.0),
            Some(StatusCode::TOO_MANY_REQUESTS),
            "too soon after the first failure"
        );
        assert_eq!(retry_refusal(&items, 11_000, true), None);
        items.push(error(4, 20_000, "provider_error"));
        assert!(
            retry_refusal(&items, 21_000, true).is_some(),
            "2 s after the 2nd"
        );
        assert_eq!(retry_refusal(&items, 22_000, true), None);
        for (o, at) in [(5, 30_000), (6, 40_000), (7, 50_000)] {
            items.push(error(o, at, "provider_error"));
        }
        let (status, why) = retry_refusal(&items, 999_999, true).unwrap();
        assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
        assert!(why.starts_with("Stopped after 5 failed attempts"), "{why}");
        // A new message starts a new count.
        items.push(user(8));
        items.push(error(9, 60_000, "provider_error"));
        assert_eq!(retry_refusal(&items, 999_999, true), None);
    }

    #[test]
    fn a_missing_account_fails_once_with_what_to_do() {
        let items = vec![user(2), error(3, 0, "provider_not_found")];
        let (status, why) = retry_refusal(&items, 999_999, false).unwrap();
        assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
        assert!(
            why.contains("Choose another account or reconnect it"),
            "{why}"
        );
        // With an account to fall back to, the retry runs there (provider_route).
        assert_eq!(retry_refusal(&items, 999_999, true), None);
    }

    #[test]
    fn nothing_failed_since_the_message_means_no_refusal() {
        assert_eq!(retry_refusal(&[user(2)], 0, false), None);
    }

    #[tokio::test]
    async fn retry_is_refused_unless_the_last_turn_failed() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        // Idle thread, nothing sent.
        let (status, _) = post_retry(&rt).await;
        assert_eq!(status, StatusCode::CONFLICT);
        // A turn still starting: busy, not failed.
        commit(&rt, "s1", send("r1", "hello"));
        let (status, _) = post_retry(&rt).await;
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(user_messages(&rt), vec!["hello"]);
    }

    #[tokio::test]
    async fn a_double_tap_never_adds_a_message() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        commit(&rt, "s1", send("r1", "hello"));
        commit(&rt, "f1", fail("r1"));
        let (a, _) = post_retry(&rt).await;
        assert_eq!(a, StatusCode::OK);
        assert!(rt.store.get_receipt(&retry_key("r1")).unwrap().is_some());
        // The second tap finds the retry starting (busy) or, if it already failed, retries that
        // run: either way the timeline keeps one message.
        let _ = post_retry(&rt).await;
        assert_eq!(user_messages(&rt), vec!["hello"]);
    }
}
