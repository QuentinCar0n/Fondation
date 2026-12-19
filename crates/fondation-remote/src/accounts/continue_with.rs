//! Resume a thread paused on a usage limit with another account.
//!
//! - `POST /api/threads/{id}/continue-with {account_id}`: by hand ("Continue with <account>").
//! - [`on_usage_limited`]: called when a turn reports its limit. It records the limit (the
//!   account is skipped until its reset, or one hour), then follows `account_limit_action`:
//!   `offer` and `wait` change nothing here (the apps offer from `GET /api/accounts`), `switch`
//!   continues on the first account with quota left, at most once per thread per hour.
//!
//! Running threads are never moved: a thread reacts only when its own turn reports the limit.

use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{
    AccountKind, AccountLimitAction, CommandEnvelope, OrchestrationCommand, RunState, SharedItem,
};
use serde::Deserialize;
use serde_json::{Value, json};

use super::api::{AccountView, LIMIT_BOOK_KEY, base_view, limit_book, list_views};
use super::limit_policy::{Candidate, LimitReaction, SwitchGuard, candidates, react};
use crate::FondationRuntime;

const SWITCH_GUARD_KEY: &str = "accounts.switch_guard.v1";

type ApiErr = (StatusCode, Json<Value>);

fn err(code: StatusCode, message: &str) -> ApiErr {
    (code, Json(json!({ "error": message })))
}

/// Main and managed accounts share history when both share `Memory` (Main is the shared folder).
fn shares_history(v: &AccountView) -> bool {
    match v.kind {
        AccountKind::Main => true,
        AccountKind::Managed => v.shared.contains(&SharedItem::Memory),
        AccountKind::External => false,
    }
}

/// The account a thread runs on: its view, or a bare view from the provider registry.
fn account_of(rt: &FondationRuntime, views: &[AccountView], instance: &str) -> Option<AccountView> {
    if let Some(v) = views.iter().find(|v| v.instance_id == instance) {
        return Some(v.clone());
    }
    let adapter = rt.providers.get(instance)?;
    Some(base_view(
        instance,
        adapter.driver_kind(),
        adapter.label().to_string(),
        AccountKind::External,
        std::path::Path::new(""),
        instance,
    ))
}

/// Dispatches `ContinueWithAccount` from `from` to `to`. Answers the new run id.
fn continue_on(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    paused_run: &str,
    from: &AccountView,
    to: &AccountView,
) -> Result<String, ApiErr> {
    let keep_session = shares_history(from) && shares_history(to);
    let note = if keep_session {
        format!(
            "Continued with {} ({} reached its limit)",
            to.label, from.label
        )
    } else {
        format!(
            "Continued with {} in a new session with a summary ({} reached its limit)",
            to.label, from.label
        )
    };
    let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("continue_with_{paused_run}_{}", to.id),
        command: OrchestrationCommand::ContinueWithAccount {
            thread_id: thread_id.into(),
            run_id: run_id.clone(),
            provider_instance_id: to.instance_id.clone(),
            keep_session,
            note,
        },
    })
    .map_err(|e| {
        if e.contains("not paused on a usage limit") {
            err(
                StatusCode::CONFLICT,
                "This thread is not paused on a usage limit.",
            )
        } else {
            err(StatusCode::INTERNAL_SERVER_ERROR, &e)
        }
    })?;
    tracing::info!(thread_id, from = %from.instance_id, to = %to.instance_id, keep_session, "thread_continued_with_account");
    Ok(run_id)
}

#[derive(Deserialize)]
struct ContinueBody {
    account_id: String,
}

async fn api_continue_with(
    State(rt): State<Arc<FondationRuntime>>,
    Path(thread_id): Path<String>,
    Json(body): Json<ContinueBody>,
) -> Result<Response, ApiErr> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()))?;
    let thread = state
        .threads
        .get(&thread_id)
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown thread."))?;
    let views = list_views(&rt, false);
    let to = views
        .iter()
        .find(|v| v.id == body.account_id || v.instance_id == body.account_id)
        .cloned()
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown account."))?;
    let from = account_of(&rt, &views, &thread.provider_instance_id)
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "This thread's account is gone."))?;
    if from.instance_id == to.instance_id {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "The thread already runs on this account.",
        ));
    }
    if from.provider != to.provider {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Pick an account of the same provider.",
        ));
    }
    let RunState::PausedUsageLimit { run_id: paused, .. } = &thread.run_state else {
        return Err(err(
            StatusCode::CONFLICT,
            "This thread is not paused on a usage limit.",
        ));
    };
    let run_id = continue_on(&rt, &thread_id, paused, &from, &to)?;
    Ok((StatusCode::ACCEPTED, Json(json!({ "run_id": run_id }))).into_response())
}

fn guard(rt: &FondationRuntime) -> SwitchGuard {
    rt.store
        .get_kv(SWITCH_GUARD_KEY)
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// A turn of `thread_id` reported its usage limit (`ProviderUsageLimited` already applied).
pub(crate) async fn on_usage_limited(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    reset_at_ms: i64,
) {
    let now = crate::now_ms();
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return;
    };
    let Some(thread) = state.threads.get(thread_id) else {
        return;
    };
    let instance = thread.provider_instance_id.clone();
    let mut book = limit_book(rt);
    book.record(&instance, reset_at_ms, now);
    book.prune(now);
    if let Ok(v) = serde_json::to_value(&book) {
        let _ = rt.store.put_kv(LIMIT_BOOK_KEY, &v, now);
    }
    if fondation_orchestrator::is_bot_home_thread(thread) {
        return;
    }
    let RunState::PausedUsageLimit { run_id: paused, .. } = &thread.run_state else {
        return;
    };
    let action = rt
        .store
        .get_settings()
        .map(|s| s.account_limit_action)
        .unwrap_or_default();
    if action != AccountLimitAction::Switch {
        return;
    }
    let views = list_views(rt, false);
    let Some(from) = account_of(rt, &views, &instance) else {
        return;
    };
    let all: Vec<Candidate> = views
        .iter()
        .map(|v| Candidate {
            instance_id: v.instance_id.clone(),
            provider: v.provider.clone(),
            signed_in: v.signed_in,
            usage_full: v.usage.iter().any(|w| w.used_percent >= 100.0),
            created_at_ms: v.created_at_ms,
        })
        .collect();
    let cands = candidates(&book, &instance, &from.provider, &all, now);
    let mut g = guard(rt);
    let LimitReaction::Switch(to_instance) = react(action, &g, thread_id, &cands, now) else {
        return;
    };
    let Some(to) = views.iter().find(|v| v.instance_id == to_instance) else {
        return;
    };
    match continue_on(rt, thread_id, paused, &from, to) {
        Ok(_) => {
            g.note(thread_id, now);
            if let Ok(v) = serde_json::to_value(&g) {
                let _ = rt.store.put_kv(SWITCH_GUARD_KEY, &v, now);
            }
        }
        Err((_, e)) => tracing::warn!(thread_id, error = %e.0, "account_auto_switch_failed"),
    }
}

pub fn router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/api/threads/{thread_id}/continue-with",
        post(api_continue_with),
    )
}
