//! Usage-limit recovery.
//!
//! A run that hits a provider usage limit pauses in `RunState::PausedUsageLimit` with the reset
//! time and an `auto_resume` flag. This module lets the clients turn auto-resume on or off and
//! resumes the thread when the reset time has passed.
//!
//! - `POST /api/shell/usage-limit/auto-resume` `{ "thread_id", "auto_resume" }`: changes the flag
//!   of a paused thread (409 when the thread is not paused on a usage limit).
//! - A background ticker (every 15 s) sends "Continue" to paused threads whose reset time has
//!   passed and whose auto-resume is on, unless the thread is snoozed. Bot home threads are
//!   left to their bot's engine (`fondation_bots::engine_provider`).

use std::sync::Arc;
use std::time::Duration;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState};
use serde::Deserialize;

use crate::FondationRuntime;

/// Text of the turn sent when a thread resumes after its usage limit reset.
pub const RESUME_TEXT: &str = "Continue";

#[derive(Debug, Deserialize)]
pub struct AutoResumeBody {
    pub thread_id: String,
    pub auto_resume: bool,
}

/// Turns auto-resume on or off for a thread paused on a usage limit.
pub fn set_auto_resume(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    auto_resume: bool,
) -> Result<(), (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let thread = state.threads.get(thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))?;
    let RunState::PausedUsageLimit {
        run_id,
        reset_at_ms,
        ..
    } = &thread.run_state
    else {
        return Err((
            StatusCode::CONFLICT,
            "thread is not paused on a usage limit".into(),
        ));
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("auto_resume_{}", uuid::Uuid::now_v7().simple()),
        command: OrchestrationCommand::ProviderUsageLimited {
            thread_id: thread_id.into(),
            run_id: run_id.clone(),
            reset_at_ms: *reset_at_ms,
            auto_resume,
        },
    })
    .map(|_| ())
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))
}

/// Resumes every paused thread whose reset time has passed and whose auto-resume is on.
/// Returns the ids of the threads it resumed.
pub fn resume_due(rt: &Arc<FondationRuntime>, now_ms: i64) -> Vec<String> {
    resume_paused(rt, now_ms, |_, reset_at_ms| reset_at_ms <= now_ms)
}

/// The limits of `instances` were refilled before their reset time: their paused threads whose
/// auto-resume is on resume now. Returns the ids of the threads it resumed.
pub(crate) fn resume_after_reset(
    rt: &Arc<FondationRuntime>,
    instances: &[String],
    now_ms: i64,
) -> Vec<String> {
    crate::accounts::api::forget_limits(rt, instances, now_ms);
    resume_paused(rt, now_ms, |instance, _| {
        instances.iter().any(|i| i == instance)
    })
}

/// Sends "Continue" to the paused threads whose auto-resume is on and for which
/// `due(provider instance, reset time)` says so.
fn resume_paused(
    rt: &Arc<FondationRuntime>,
    now_ms: i64,
    due: impl Fn(&str, i64) -> bool,
) -> Vec<String> {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return vec![];
    };
    let mut resumed = vec![];
    for thread in state.threads.values() {
        let RunState::PausedUsageLimit {
            run_id,
            reset_at_ms,
            auto_resume,
            snoozed,
            ..
        } = &thread.run_state
        else {
            continue;
        };
        // A bot home thread: its bot's engine sends the turn on itself at the reset time.
        if fondation_bots::guard::is_bot_home_thread(thread) {
            continue;
        }
        let thread_snoozed = thread.snoozed_until_ms.is_some_and(|until| until > now_ms);
        if !auto_resume
            || *snoozed
            || thread_snoozed
            || !due(&thread.provider_instance_id, *reset_at_ms)
        {
            continue;
        }
        let ok = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("auto_resume_turn_{run_id}_{reset_at_ms}"),
            command: OrchestrationCommand::SendTurn {
                sender: Some(fondation_orchestrator::limit_resume_sender()),
                model_options: None,
                thread_id: thread.id.clone(),
                run_id: format!("run_{}", uuid::Uuid::now_v7().simple()),
                text: RESUME_TEXT.into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        });
        if ok.is_ok() {
            resumed.push(thread.id.clone());
        }
    }
    resumed
}

async fn api_auto_resume(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<AutoResumeBody>,
) -> Result<StatusCode, (StatusCode, String)> {
    set_auto_resume(&rt, &body.thread_id, body.auto_resume).map(|_| StatusCode::NO_CONTENT)
}

/// Router plus the auto-resume ticker (started only inside a Tokio runtime).
pub fn usage_limit_router(rt: Arc<FondationRuntime>) -> Router {
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        let ticker_rt = Arc::clone(&rt);
        handle.spawn(async move {
            let mut every = tokio::time::interval(Duration::from_secs(15));
            loop {
                every.tick().await;
                resume_due(&ticker_rt, crate::now_ms());
            }
        });
    }
    Router::new()
        .route("/api/shell/usage-limit/auto-resume", post(api_auto_resume))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use std::path::Path;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn paused_thread(rt: &Arc<FondationRuntime>, tid: &str, reset_at_ms: i64, auto_resume: bool) {
        paused_thread_with(rt, tid, reset_at_ms, auto_resume, None);
    }

    /// `paused_thread` with a link origin (`bot:<id>` makes a bot home thread, which only the
    /// bots runtime path may create).
    fn paused_thread_with(
        rt: &Arc<FondationRuntime>,
        tid: &str,
        reset_at_ms: i64,
        auto_resume: bool,
        link_origin: Option<&str>,
    ) {
        let repo = tempfile::tempdir().unwrap();
        rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("cp_{tid}"),
            command: OrchestrationCommand::CreateProject {
                project_id: format!("prj_{tid}"),
                name: "p".into(),
                root_path: repo.path().to_string_lossy().into(),
            },
        })
        .unwrap();
        rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.into(),
                project_id: format!("prj_{tid}"),
                title: "t".into(),
                provider_instance_id: "claude-default".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: link_origin.map(str::to_string),
                is_side_chat: false,
            },
        })
        .unwrap();
        // The limit hits a live run: the turn is committed without running its effects (no
        // provider is registered here), so the run stays `Starting` until the limit arrives.
        let state = rt.store.load_orchestrator_state().unwrap();
        let start = fondation_orchestrator::decide(
            &state,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: tid.into(),
                run_id: format!("run_{tid}"),
                text: "go".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            crate::now_ms(),
        )
        .unwrap();
        rt.store
            .commit_decision(&format!("st_{tid}"), &start, crate::now_ms())
            .unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("ul_{tid}"),
            command: OrchestrationCommand::ProviderUsageLimited {
                thread_id: tid.into(),
                run_id: format!("run_{tid}"),
                reset_at_ms,
                auto_resume,
            },
        })
        .unwrap();
    }

    fn auto_resume_of(rt: &Arc<FondationRuntime>, tid: &str) -> Option<bool> {
        match rt
            .store
            .load_orchestrator_state()
            .unwrap()
            .threads
            .get(tid)
            .unwrap()
            .run_state
        {
            RunState::PausedUsageLimit { auto_resume, .. } => Some(auto_resume),
            _ => None,
        }
    }

    #[tokio::test]
    async fn auto_resume_can_be_turned_on_and_off() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        paused_thread(&rt, "thr_ul", crate::now_ms() + 3_600_000, false);
        set_auto_resume(&rt, "thr_ul", true).unwrap();
        assert_eq!(auto_resume_of(&rt, "thr_ul"), Some(true));
        set_auto_resume(&rt, "thr_ul", false).unwrap();
        assert_eq!(auto_resume_of(&rt, "thr_ul"), Some(false));
        // Not before the reset time.
        assert!(resume_due(&rt, crate::now_ms()).is_empty());
        assert_eq!(
            set_auto_resume(&rt, "thr_missing", true).unwrap_err().0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn due_threads_resume_only_with_auto_resume_on() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let past = crate::now_ms() - 1_000;
        paused_thread(&rt, "thr_on", past, true);
        paused_thread(&rt, "thr_off", past, false);
        let resumed = resume_due(&rt, crate::now_ms());
        assert_eq!(resumed, vec!["thr_on".to_string()]);
        assert_eq!(
            auto_resume_of(&rt, "thr_on"),
            None,
            "thr_on left the paused state"
        );
        assert_eq!(auto_resume_of(&rt, "thr_off"), Some(false));
        // Once resumed it is no longer paused: a second pass does nothing.
        assert!(resume_due(&rt, crate::now_ms()).is_empty());
    }

    /// I2: a bot home thread is resumed by its bot's engine (its own key, mode and run id),
    /// never by this ticker: a "Continue" here would land in the bot inbox every 15 s.
    #[tokio::test]
    async fn bot_home_threads_are_left_to_their_bot() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let past = crate::now_ms() - 1_000;
        paused_thread_with(&rt, "thr_home", past, true, Some("bot:bot_x"));
        paused_thread(&rt, "thr_plain", past, true);
        assert_eq!(
            resume_due(&rt, crate::now_ms()),
            vec!["thr_plain".to_string()]
        );
        assert_eq!(auto_resume_of(&rt, "thr_home"), Some(true), "still paused");
    }

    /// A reset used early resumes the threads of that account only, without waiting for the old
    /// reset time, and never one whose auto-resume is off.
    #[tokio::test]
    async fn a_reset_resumes_the_threads_of_its_account() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let later = crate::now_ms() + 3_600_000;
        paused_thread(&rt, "thr_on", later, true);
        paused_thread(&rt, "thr_off", later, false);
        paused_thread_with(&rt, "thr_home", later, true, Some("bot:bot_x"));
        let now = crate::now_ms();
        assert!(resume_after_reset(&rt, &["codex-default".into()], now).is_empty());
        assert_eq!(
            resume_after_reset(&rt, &["claude-default".into()], now),
            vec!["thr_on".to_string()]
        );
        assert_eq!(auto_resume_of(&rt, "thr_off"), Some(false));
        assert_eq!(auto_resume_of(&rt, "thr_home"), Some(true));
    }

    #[tokio::test]
    async fn route_refuses_threads_that_are_not_paused() {
        use axum::body::Body;
        use axum::http::Request;
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        paused_thread(&rt, "thr_r", crate::now_ms() + 60_000, false);
        let app = usage_limit_router(Arc::clone(&rt));
        let req = |body: &str| {
            Request::builder()
                .method("POST")
                .uri("/api/shell/usage-limit/auto-resume")
                .header("content-type", "application/json")
                .body(Body::from(body.to_string()))
                .unwrap()
        };
        let ok = app
            .clone()
            .oneshot(req(r#"{"thread_id":"thr_r","auto_resume":true}"#))
            .await
            .unwrap();
        assert_eq!(ok.status(), StatusCode::NO_CONTENT);
        assert_eq!(auto_resume_of(&rt, "thr_r"), Some(true));
        let missing = app
            .oneshot(req(r#"{"thread_id":"thr_x","auto_resume":true}"#))
            .await
            .unwrap();
        assert_eq!(missing.status(), StatusCode::NOT_FOUND);
    }
}
