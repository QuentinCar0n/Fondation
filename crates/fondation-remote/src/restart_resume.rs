//! Restart-safe turns (pilot 2026-12-15, bug 4).
//!
//! A daemon restart (`launchctl kickstart -k` during an app update, a crash, launchd itself)
//! used to kill every running turn for good. This module makes a restart non-destructive:
//!
//! 1. Graceful shutdown ([`graceful_shutdown`], on SIGTERM or SIGINT): new turns are refused
//!    ([`Lifecycle`] "draining"), running turns get a short drain window to finish on their own,
//!    then the dispatch path is frozen, the turns still in flight are written to the
//!    [`MARKER_KEY`] KV entry (thread, run, provider session id, state) and their provider
//!    processes are killed. Freezing first means the kill never commits a "failed" or
//!    "cancelled" state: the persisted run stays in flight for the next boot. Killing (instead of
//!    leaving the CLI orphaned) guarantees two processes never drive the same native session.
//! 2. Boot ([`crate::boot_recovery`]): every interrupted run ends with a compact
//!    "Interrupted by restart" row (code [`crate::boot_recovery::DAEMON_RESTARTED_CODE`]). When
//!    the "Resume interrupted turns after restart" setting is on ([`resume_enabled`], default
//!    on) and the provider can resume its native session (Claude `--resume <session>`, Codex
//!    thread resume), a new turn starts at once on that session with a short visible nudge
//!    ([`RESUME_TEXT`], sent by the app, never a copy of the user's message) and a hidden
//!    instruction ([`resume_context`]) not to repeat completed tool calls. Otherwise the row
//!    offers "Retry", which calls `POST /api/threads/{id}/resume-after-restart` (same resume; a
//!    provider without a session gets the conversation replayed).
//!
//! The resume command's idempotency key is derived from the interrupted run, so a boot, a
//! second boot and a "Retry" tap can never start the same resume twice.
//!
//! Why resume rather than keeping provider processes alive across the restart: the agents are
//! driven over stdin/stdout pipes owned by the daemon (stream-json for Claude, JSON-RPC for
//! Codex and ACP agents), and launchd kills the whole job process group when the daemon stops.
//! Surviving would need a per-turn supervisor process that owns the pipes, outlives the job
//! (`AbandonProcessGroup`), buffers events while no daemon listens and re-attaches over a
//! socket, plus re-binding pending approvals (their resolvers live in daemon memory). That is a
//! second long-lived process per turn with its own crash modes, for the few seconds a restart
//! takes. Every provider Fondation runs persists its conversation natively, so resuming the
//! session keeps the agent's full context at the cost of one turn boundary, with nothing left
//! running unobserved.

use std::sync::Arc;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_orchestrator::{OrchestratorState, current_run_id};
use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, QueuedSender, RunState, ThreadSummary, TurnItemKind,
};
use fondation_store::FondationStore;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::FondationRuntime;

// Stages, in order; the default (0) is running.
const DRAINING: u8 = 1;
const FROZEN: u8 = 2;

/// Where the daemon is in its shutdown: running, draining (no new turns) or frozen (nothing is
/// committed any more; the process is about to exit).
#[derive(Debug, Default)]
pub struct Lifecycle(AtomicU8);

impl Lifecycle {
    pub fn is_draining(&self) -> bool {
        self.0.load(Ordering::SeqCst) >= DRAINING
    }

    pub fn is_frozen(&self) -> bool {
        self.0.load(Ordering::SeqCst) == FROZEN
    }

    fn set(&self, stage: u8) {
        self.0.fetch_max(stage, Ordering::SeqCst);
    }
}

/// Error of a turn sent while the daemon drains before a restart. Clients keep the draft.
pub const RESTARTING_MESSAGE: &str = "Fondation is restarting. Send the message again in a moment.";

/// Error of any command sent after the freeze.
pub const FROZEN_MESSAGE: &str = "Fondation is restarting.";

/// `error` is one of the two refusals of a restart: the same request can go again after it.
pub fn is_refusal(error: &str) -> bool {
    error == RESTARTING_MESSAGE || error == FROZEN_MESSAGE
}

/// Why `command` is refused at this stage of the shutdown, or `None`.
pub fn refusal(lifecycle: &Lifecycle, command: &OrchestrationCommand) -> Option<&'static str> {
    if lifecycle.is_frozen() {
        return Some(FROZEN_MESSAGE);
    }
    if lifecycle.is_draining() && matches!(command, OrchestrationCommand::SendTurn { .. }) {
        return Some(RESTARTING_MESSAGE);
    }
    None
}

// ── Setting ──

/// KV key of "Resume interrupted turns after restart" (Mac and iOS settings write it).
pub const GLOBAL_KEY: &str = "settings.continueAfterRestart";

/// KV key of a project's override.
pub fn project_key(project_id: &str) -> String {
    format!("settings.project.{project_id}.continueAfterRestart")
}

/// Whether interrupted turns resume after a restart: project override, else global switch,
/// else on.
pub fn resume_enabled(store: &FondationStore, project_id: Option<&str>) -> bool {
    let mut keys = Vec::new();
    if let Some(p) = project_id.filter(|p| !p.is_empty()) {
        keys.push(project_key(p));
    }
    keys.push(GLOBAL_KEY.to_string());
    for key in keys {
        if let Ok(Some(value)) = store.get_kv(&key)
            && let Some(on) = parse_switch(&value)
        {
            return on;
        }
    }
    true
}

fn parse_switch(value: &Value) -> Option<bool> {
    match value {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => n.as_i64().map(|n| n != 0),
        Value::String(s) => match s.trim() {
            "true" | "1" => Some(true),
            "false" | "0" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

// ── Interrupted runs ──

/// KV entry written by a graceful shutdown: the turns it interrupted.
pub const MARKER_KEY: &str = "daemon.restart.interrupted_runs";

/// A turn a restart interrupted, as the shutdown saw it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InterruptedRun {
    pub thread_id: String,
    pub run_id: String,
    pub provider_instance_id: String,
    /// Native session to resume (Claude session id, Codex thread id), when the provider gave one.
    pub provider_session_id: Option<String>,
    /// `starting`, `running`, `awaiting_input` or `compacting`.
    pub state: String,
    pub at_ms: i64,
}

/// State name of a run a restart interrupts, or `None` when the thread is not mid-turn.
/// `AwaitingCheckpoint` is left out: its provider already finished (boot completes it again).
pub fn interrupted_state(state: &RunState) -> Option<&'static str> {
    match state {
        RunState::Starting { .. } => Some("starting"),
        RunState::Running { .. } => Some("running"),
        RunState::AwaitingInput { .. } => Some("awaiting_input"),
        RunState::Compacting { .. } => Some("compacting"),
        _ => None,
    }
}

/// Every turn of `state` a restart now would interrupt, by thread id.
pub fn in_flight(state: &OrchestratorState, at_ms: i64) -> Vec<InterruptedRun> {
    let mut runs: Vec<InterruptedRun> = state
        .threads
        .iter()
        .filter_map(|(thread_id, t)| {
            let name = interrupted_state(&t.run_state)?;
            Some(InterruptedRun {
                thread_id: thread_id.clone(),
                run_id: current_run_id(&t.run_state)?.to_string(),
                provider_instance_id: t.provider_instance_id.clone(),
                provider_session_id: t.provider_session_id.clone(),
                state: name.into(),
                at_ms,
            })
        })
        .collect();
    runs.sort_by(|a, b| a.thread_id.cmp(&b.thread_id));
    runs
}

/// Reads and clears the shutdown marker. `None` when the last stop was not graceful (crash,
/// SIGKILL) or nothing was running.
pub fn take_marker(store: &FondationStore) -> Option<Vec<InterruptedRun>> {
    let value = store.get_kv(MARKER_KEY).ok().flatten()?;
    let _ = store.delete_kv(MARKER_KEY);
    serde_json::from_value(value).ok()
}

// ── Graceful shutdown ──

/// What a graceful shutdown did.
#[derive(Debug, Clone, Default)]
pub struct ShutdownReport {
    /// Turns in flight when the shutdown began.
    pub in_flight_at_start: usize,
    /// Turns that finished during the drain window.
    pub drained: usize,
    /// Turns still running at the freeze, persisted for the next boot.
    pub interrupted: Vec<InterruptedRun>,
    pub elapsed_ms: u64,
}

/// Called once by `fondationd up`, which runs [`graceful_shutdown`] on SIGTERM and SIGINT: the
/// agent browser's own signal handler then stops Chromium without ending the process first.
pub fn claim_exit_signals() {
    fondation_browser::host_handles_exit_signals();
}

/// Drain window of a graceful shutdown: `FONDATION_SHUTDOWN_DRAIN_MS`, else 3 s. Well under
/// launchd's 20 s `ExitTimeOut`.
pub fn drain_window() -> Duration {
    std::env::var("FONDATION_SHUTDOWN_DRAIN_MS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .map(Duration::from_millis)
        .unwrap_or(Duration::from_secs(3))
}

fn busy_count(rt: &FondationRuntime) -> usize {
    rt.store
        .load_orchestrator_state()
        .map(|st| {
            st.threads
                .values()
                .filter(|t| fondation_orchestrator::thread_is_working(&t.run_state))
                .count()
        })
        .unwrap_or(0)
}

/// Stops the daemon's turns without losing them (see the module comment). Returns once every
/// provider process of an interrupted turn was told to die; the caller then exits.
pub async fn graceful_shutdown(rt: &Arc<FondationRuntime>, drain: Duration) -> ShutdownReport {
    let t0 = Instant::now();
    rt.lifecycle.set(DRAINING);
    let in_flight_at_start = busy_count(rt);
    tracing::info!(
        in_flight = in_flight_at_start,
        drain_ms = drain.as_millis() as u64,
        "shutdown_draining"
    );
    while busy_count(rt) > 0 && t0.elapsed() < drain {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // Freeze under the dispatch lock: no commit can land between the snapshot and the freeze.
    let interrupted = {
        let _guard = rt.dispatch_lock.lock();
        rt.lifecycle.set(FROZEN);
        // Background loops (schedulers, tickers) stop starting new work.
        rt.shutdown.cancel();
        rt.store
            .load_orchestrator_state()
            .map(|st| in_flight(&st, crate::now_ms()))
            .unwrap_or_default()
    };
    if !interrupted.is_empty()
        && let Ok(value) = serde_json::to_value(&interrupted)
        && let Err(e) = rt.store.put_kv(MARKER_KEY, &value, crate::now_ms())
    {
        tracing::warn!(error = %e, "shutdown_marker_write_failed");
    }
    for run in &interrupted {
        if let Some(adapter) = rt.providers.get(&run.provider_instance_id) {
            let _ = adapter.force_stop(&run.thread_id).await;
        }
    }
    fondation_browser::stop_all_browsers();
    let report = ShutdownReport {
        in_flight_at_start,
        drained: in_flight_at_start.saturating_sub(interrupted.len()),
        elapsed_ms: t0.elapsed().as_millis() as u64,
        interrupted,
    };
    tracing::info!(
        drained = report.drained,
        interrupted = report.interrupted.len(),
        duration_ms = report.elapsed_ms,
        "shutdown_frozen"
    );
    report
}

// ── Resume ──

/// Visible text of the turn that resumes an interrupted one (sent by the app, not the user).
pub const RESUME_TEXT: &str = fondation_providers::RESUME_AFTER_RESTART_TEXT;

/// Label of the app sender of that turn ("Sent by Fondation: Resumed after restart").
pub const RESUME_SENDER_LABEL: &str = "Resumed after restart";

/// Hidden instruction given to the provider before [`RESUME_TEXT`]: continue without redoing
/// completed tool calls. `last_user_message` is quoted so a turn that never reached the agent
/// still has its request.
pub fn resume_context(last_user_message: Option<&str>) -> String {
    let mut text = String::from(
        "Fondation, the app that runs you, restarted while you were working on the user's last \
         request, and your previous process was stopped in the middle of that turn. Continue the \
         work from where it stopped. Tool calls that already completed have taken effect: before \
         repeating a command or a file edit, check the current state (read the files, run git \
         status) and only redo what is missing. If you were waiting for an approval, ask again.",
    );
    if let Some(msg) = last_user_message.map(str::trim).filter(|m| !m.is_empty()) {
        text.push_str("\n\nFor reference, the user's last message was:\n\n");
        text.push_str(msg);
    }
    text
}

fn context_key(thread_id: &str) -> String {
    format!("restart.resume_context.{thread_id}")
}

/// Puts the pending resume instruction of `thread_id` (if any) before `handoff`: called by the
/// turn's start effect, once.
pub fn take_context(
    store: &FondationStore,
    thread_id: &str,
    handoff: Option<String>,
) -> Option<String> {
    let key = context_key(thread_id);
    let Some(Value::String(ctx)) = store.get_kv(&key).ok().flatten() else {
        return handoff;
    };
    let _ = store.delete_kv(&key);
    Some(match handoff {
        Some(h) if !h.trim().is_empty() => format!("{h}\n\n{ctx}"),
        _ => ctx,
    })
}

/// Whether the provider of `thread` can resume its native session after a restart.
pub fn native_resume_possible(rt: &FondationRuntime, thread: &ThreadSummary) -> bool {
    let Some(adapter) = rt.providers.get(&thread.provider_instance_id) else {
        return false;
    };
    let Some(sid) = thread.provider_session_id.as_deref() else {
        return false;
    };
    adapter.capabilities().can_resume_session && adapter.session_resumable(sid, &[]) != Some(false)
}

/// Whether boot resumes `thread` on its own: setting on and native resume possible.
pub fn auto_resume(rt: &FondationRuntime, thread: &ThreadSummary) -> bool {
    resume_enabled(&rt.store, Some(&thread.project_id)) && native_resume_possible(rt, thread)
}

/// Idempotency key of the turn resuming `interrupted_run_id`: one resume per interrupted run.
pub fn resume_key(interrupted_run_id: &str) -> String {
    format!("restart_resume_{interrupted_run_id}")
}

/// Starts the turn that resumes `interrupted_run_id` on `thread_id`. Without a resumable native
/// session the new session gets the conversation replayed. Returns the new run id.
pub fn resume(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    interrupted_run_id: &str,
) -> Result<String, String> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    let thread = state
        .threads
        .get(thread_id)
        .ok_or_else(|| format!("thread {thread_id} not found"))?;
    let native = native_resume_possible(rt, thread);
    let last_user = crate::timeline::load_all_items(&rt.store, thread_id)
        .ok()
        .and_then(|items| {
            items.into_iter().rev().find_map(|i| match i.kind {
                TurnItemKind::UserMessage { text, sender, .. }
                    if sender.is_none() && !text.trim().is_empty() =>
                {
                    Some(text)
                }
                _ => None,
            })
        });
    let _ = rt.store.put_kv(
        &context_key(thread_id),
        &Value::String(resume_context(last_user.as_deref())),
        crate::now_ms(),
    );
    if !native {
        crate::timeline::mark_context_replay(&rt.store, thread_id);
    }
    let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
    let sent = rt.dispatch(CommandEnvelope {
        idempotency_key: resume_key(interrupted_run_id),
        command: OrchestrationCommand::SendTurn {
            thread_id: thread_id.into(),
            run_id: run_id.clone(),
            text: RESUME_TEXT.into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: Some(QueuedSender {
                attribution: "app".into(),
                label: Some(RESUME_SENDER_LABEL.into()),
                thread_id: None,
                task_id: None,
            }),
        },
    });
    match sent {
        Ok(_) => {
            tracing::info!(thread_id, interrupted_run_id, run_id = %run_id, native, "restart_resume_started");
            Ok(run_id)
        }
        Err(e) => {
            let _ = rt.store.delete_kv(&context_key(thread_id));
            Err(e)
        }
    }
}

// ── "Retry" ──

#[derive(Debug, Serialize)]
pub struct ResumeAnswer {
    pub run_id: String,
}

/// `POST /api/threads/{id}/resume-after-restart`: "Retry" of an "Interrupted by restart" row.
/// 409 when the thread's last run did not end by a restart (already resumed, or a newer turn).
async fn api_resume(
    State(rt): State<Arc<FondationRuntime>>,
    Path(thread_id): Path<String>,
) -> Result<Json<ResumeAnswer>, (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let thread = state.threads.get(&thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))?;
    let interrupted = match &thread.run_state {
        RunState::Failed { run_id, code, .. }
            if code == crate::boot_recovery::DAEMON_RESTARTED_CODE =>
        {
            run_id.clone()
        }
        _ => {
            return Err((
                StatusCode::CONFLICT,
                "The thread's last turn was not interrupted by a restart.".into(),
            ));
        }
    };
    resume(&rt, &thread_id, &interrupted)
        .map(|run_id| Json(ResumeAnswer { run_id }))
        .map_err(|e| (StatusCode::CONFLICT, e))
}

pub fn restart_resume_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route(
            "/api/threads/{thread_id}/resume-after-restart",
            post(api_resume),
        )
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lifecycle_refuses_turns_while_draining_and_everything_once_frozen() {
        let l = Lifecycle::default();
        let send = OrchestrationCommand::SendTurn {
            thread_id: "t".into(),
            run_id: "r".into(),
            text: "hi".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: None,
        };
        let cancel = OrchestrationCommand::CancelRun {
            thread_id: "t".into(),
            reason: "user".into(),
        };
        assert_eq!(refusal(&l, &send), None);
        l.set(DRAINING);
        assert_eq!(refusal(&l, &send), Some(RESTARTING_MESSAGE));
        assert_eq!(
            refusal(&l, &cancel),
            None,
            "draining still accepts the rest"
        );
        l.set(FROZEN);
        assert_eq!(refusal(&l, &cancel), Some(FROZEN_MESSAGE));
        // Never goes back.
        l.set(DRAINING);
        assert!(l.is_frozen());
    }

    /// #16: 503 tells the outbox of a device to keep the message and send it after the restart.
    #[test]
    fn a_refusal_of_the_restart_answers_503() {
        for m in [RESTARTING_MESSAGE, FROZEN_MESSAGE] {
            assert_eq!(
                crate::bots_glue::dispatch_error_status(m),
                axum::http::StatusCode::SERVICE_UNAVAILABLE
            );
        }
    }

    #[test]
    fn setting_defaults_on_and_project_overrides_global() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        assert!(resume_enabled(&store, Some("p1")));
        store.put_kv(GLOBAL_KEY, &Value::Bool(false), 1).unwrap();
        assert!(!resume_enabled(&store, Some("p1")));
        store
            .put_kv(&project_key("p1"), &Value::String("1".into()), 1)
            .unwrap();
        assert!(resume_enabled(&store, Some("p1")));
        assert!(!resume_enabled(&store, Some("p2")));
    }

    #[test]
    fn resume_context_quotes_the_last_message_and_is_taken_once() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        let ctx = resume_context(Some("fix the failing test"));
        assert!(ctx.contains("check the current state"));
        assert!(ctx.ends_with("fix the failing test"));
        assert!(!resume_context(None).contains("last message"));
        store
            .put_kv(&context_key("t1"), &Value::String("note".into()), 1)
            .unwrap();
        assert_eq!(
            take_context(&store, "t1", Some("handoff".into())).as_deref(),
            Some("handoff\n\nnote")
        );
        assert_eq!(take_context(&store, "t1", None), None, "taken once");
        assert_eq!(
            take_context(&store, "t2", Some("h".into())).as_deref(),
            Some("h")
        );
    }

    #[test]
    fn in_flight_lists_mid_turn_states_only() {
        // A real thread record, built the way the daemon builds it.
        let base = {
            let mut st = OrchestratorState::default();
            let p = fondation_orchestrator::decide(
                &st,
                OrchestrationCommand::CreateProject {
                    project_id: "p1".into(),
                    name: "P".into(),
                    root_path: "/tmp/p".into(),
                },
                1,
            )
            .unwrap();
            for e in p.events {
                if let fondation_protocol::DomainEvent::ProjectUpserted(p) = e {
                    st.projects.insert(p.id.clone(), p);
                }
            }
            let d = fondation_orchestrator::decide(
                &st,
                OrchestrationCommand::CreateThread {
                    thread_id: "x".into(),
                    project_id: "p1".into(),
                    title: "T".into(),
                    provider_instance_id: "replay".into(),
                    model_id: None,
                    runtime_mode: fondation_protocol::RuntimeMode::Auto,
                    interaction_mode: fondation_protocol::InteractionMode::Default,
                    use_worktree: false,
                    base_branch: None,
                    parent_thread_id: None,
                    link_origin: None,
                    is_side_chat: false,
                },
                1,
            )
            .unwrap();
            d.events
                .into_iter()
                .find_map(|e| match e {
                    fondation_protocol::DomainEvent::ThreadUpserted(t) => Some(t),
                    _ => None,
                })
                .unwrap()
        };
        let mut st = OrchestratorState::default();
        let mk = |run_state: RunState| ThreadSummary {
            run_state,
            provider_session_id: Some("sess".into()),
            ..base.clone()
        };
        st.threads.insert(
            "a".into(),
            mk(RunState::Running {
                run_id: "ra".into(),
                started_at_ms: 1,
                pending_steers: vec![],
            }),
        );
        st.threads.insert(
            "b".into(),
            mk(RunState::Completed {
                run_id: "rb".into(),
                duration_ms: 1,
            }),
        );
        st.threads.insert(
            "c".into(),
            mk(RunState::AwaitingCheckpoint {
                run_id: "rc".into(),
                started_at_ms: 1,
                provider_completed_at_ms: 2,
                queued_commands: vec![],
            }),
        );
        let runs = in_flight(&st, 5);
        assert_eq!(runs.len(), 1);
        assert_eq!(runs[0].thread_id, "a");
        assert_eq!(runs[0].run_id, "ra");
        assert_eq!(runs[0].state, "running");
        assert_eq!(runs[0].provider_session_id.as_deref(), Some("sess"));
    }
}
