//! Force stop.
//!
//! `POST /api/shell/force-stop` `{ "thread_id" }` kills the provider process of the thread's turn
//! (SIGKILL through `ProviderAdapter::force_stop`) and ends the run as cancelled, even when the
//! provider never acknowledged the turn (a run stuck in `Starting`). The kill also applies after a
//! plain Stop, when the run already shows as cancelled but its process ignored SIGTERM.
//! Answers 200 `{ "outcome", "shared_with_thread_ids" }`, or 404 for an
//! unknown thread. `outcome` is `stopped`, `releasing` (the killed process has not exited yet) or
//! `shared` (other working threads run on the same process, so it is left running and only this
//! turn ends).

use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState};
use serde::{Deserialize, Serialize};

use crate::CoreRuntime;

#[derive(Debug, Deserialize)]
pub struct ForceStopBody {
    pub thread_id: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ForceStopResult {
    pub outcome: &'static str,
    pub shared_with_thread_ids: Vec<String>,
}

/// Outcome of a force stop: `shared` when other working threads use the process, `releasing`
/// when the killed process still exists, `stopped` otherwise.
pub fn force_stop_outcome(shared_with: Vec<String>, still_alive: bool) -> ForceStopResult {
    let outcome = if !shared_with.is_empty() {
        "shared"
    } else if still_alive {
        "releasing"
    } else {
        "stopped"
    };
    ForceStopResult {
        outcome,
        shared_with_thread_ids: shared_with,
    }
}

/// Test hook for proof runs on a private daemon: `FONDATION_TEST_SHARED_AGENT=1` makes every other
/// working thread of the same provider instance count as sharing the process (Codex app-server
/// case), since Fondation's per-thread adapters never share one on their own.
fn simulate_shared_process() -> bool {
    std::env::var("FONDATION_TEST_SHARED_AGENT").as_deref() == Ok("1")
}

#[cfg(windows)]
fn pid_exists(pid: u32) -> bool {
    fondation_platform::process::live_image(pid).is_some()
}

#[cfg(not(windows))]
fn pid_exists(pid: u32) -> bool {
    std::process::Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

/// Commands that end a live run as cancelled, from its current state. Empty when nothing runs.
pub fn cancel_commands(thread_id: &str, state: &RunState) -> Vec<OrchestrationCommand> {
    let cancel = OrchestrationCommand::CancelRun {
        thread_id: thread_id.into(),
        reason: "force_stop".into(),
    };
    match state {
        // The provider never confirmed the turn: ask for the cancel, then confirm the start so the
        // orchestrator turns the pending cancel into `Cancelled`.
        RunState::Starting { run_id, .. } => vec![
            cancel,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: thread_id.into(),
                run_id: run_id.clone(),
            },
        ],
        RunState::Running { .. } | RunState::AwaitingInput { .. } | RunState::Compacting { .. } => {
            vec![cancel]
        }
        _ => vec![],
    }
}

async fn api_force_stop(
    State(rt): State<Arc<CoreRuntime>>,
    Json(body): Json<ForceStopBody>,
) -> Result<Json<ForceStopResult>, (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let thread = state.threads.get(&body.thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {} not found", body.thread_id),
    ))?;
    let commands = cancel_commands(&body.thread_id, &thread.run_state);
    let mut shared_with = Vec::new();
    let mut killed_pid = None;
    if let Some(adapter) = rt
        .thread_provider(&body.thread_id)
        .and_then(|pid| rt.providers.get(&pid))
    {
        let pid = adapter.running_pid(&body.thread_id);
        if let Some(pid) = pid {
            shared_with = state
                .threads
                .iter()
                .filter(|(id, t)| {
                    id.as_str() != body.thread_id
                        && !cancel_commands(id, &t.run_state).is_empty()
                        && (adapter.running_pid(id) == Some(pid)
                            || (simulate_shared_process()
                                && rt.thread_provider(id).as_deref()
                                    == Some(adapter.instance_id())))
                })
                .map(|(id, _)| id.clone())
                .collect();
            shared_with.sort();
        }
        if shared_with.is_empty() {
            let _ = adapter.force_stop(&body.thread_id).await;
            killed_pid = pid;
        }
    }
    for command in commands {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("force_stop_{}", uuid::Uuid::now_v7().simple()),
            command,
        })
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    }
    let still_alive = match killed_pid {
        Some(pid) => {
            tokio::time::sleep(std::time::Duration::from_millis(300)).await;
            pid_exists(pid)
        }
        None => false,
    };
    Ok(Json(force_stop_outcome(shared_with, still_alive)))
}

pub fn force_stop_router(rt: Arc<CoreRuntime>) -> Router {
    Router::new()
        .route("/api/shell/force-stop", post(api_force_stop))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn force_stop_cancels_a_starting_run_then_confirms_it() {
        let starting = RunState::Starting {
            run_id: "r1".into(),
            phase: "launching".into(),
            turn_started: false,
            cancel_requested: false,
            started_at_ms: 1,
        };
        let cmds = cancel_commands("t1", &starting);
        assert_eq!(cmds.len(), 2);
        assert!(
            matches!(&cmds[0], OrchestrationCommand::CancelRun { reason, .. } if reason == "force_stop")
        );
        assert!(
            matches!(&cmds[1], OrchestrationCommand::ProviderTurnStarted { run_id, .. } if run_id == "r1")
        );
    }

    #[test]
    fn force_stop_outcome_prefers_shared_then_releasing() {
        assert_eq!(
            force_stop_outcome(vec!["t2".into()], true).outcome,
            "shared"
        );
        assert_eq!(force_stop_outcome(vec![], true).outcome, "releasing");
        assert_eq!(force_stop_outcome(vec![], false).outcome, "stopped");
    }

    #[test]
    fn force_stop_cancels_a_running_run_and_ignores_idle_threads() {
        let running = RunState::Running {
            run_id: "r2".into(),
            started_at_ms: 1,
            pending_steers: vec![],
        };
        assert_eq!(cancel_commands("t1", &running).len(), 1);
        assert!(cancel_commands("t1", &RunState::Idle).is_empty());
    }
}
