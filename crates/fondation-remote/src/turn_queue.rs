//! Queued follow-up messages over HTTP.
//!
//! - `GET    /api/threads/{thread_id}/queue` lists the queue, next to send first, with what "Send now" does.
//! - `DELETE /api/threads/{thread_id}/queue/{run_id}` removes a message ("Remove queued message").
//! - `PATCH  /api/threads/{thread_id}/queue/{run_id}` `{ "text", "attachments"? }` saves an edited message;
//!   `attachments` lists the blake3 hashes of the files it keeps.
//! - `POST   /api/threads/{thread_id}/queue/{run_id}/move` `{ "before_run_id" }` reorders (Move up / down).
//! - `POST   /api/threads/{thread_id}/queue/{run_id}/send-now` sends it now: a new turn when the thread
//!   is idle, a steer of the live run when it works.
//!
//! - `POST /api/threads/{thread_id}/queue/resume` resumes a paused queue:
//!   the first message starts a turn. A usage limit keeps it paused (409, "Could not resume queue").
//!
//! The send uses the mode, model and options the message was sent with, like the automatic drain;
//! what it does not say stays as the thread has it.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, patch, post};
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, QueuedTurn, RunState};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

pub fn turn_queue_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/threads/{thread_id}/queue", get(api_list))
        .route(
            "/api/threads/{thread_id}/queue/{run_id}",
            patch(api_edit).delete(api_remove),
        )
        .route(
            "/api/threads/{thread_id}/queue/{run_id}/move",
            post(api_move),
        )
        .route(
            "/api/threads/{thread_id}/queue/{run_id}/send-now",
            post(api_send_now),
        )
        .route("/api/threads/{thread_id}/queue/resume", post(api_resume))
}

/// The queue only drains when a turn completes: after a stop, a failure or a usage limit the waiting
/// messages stay put until the user resumes them. A completed or idle thread
/// that still has messages lost its drain (a restart between the turn end and the drain): it is
/// held too, so "Resume queue" sends it (B4).
pub fn queue_held(state: &RunState, queued: usize) -> bool {
    queued > 0
        && matches!(
            state,
            RunState::Idle
                | RunState::Completed { .. }
                | RunState::Cancelled { .. }
                | RunState::Failed { .. }
                | RunState::PausedUsageLimit { .. }
        )
}

/// Message shown when a usage limit keeps the queue paused.
pub const USAGE_LIMIT_HOLDS_QUEUE: &str =
    "The usage limit has not reset yet. Resume the thread from the composer to continue.";

/// What "Send now" does for the thread's current run state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SendNowMode {
    /// The thread is idle: the message starts its own turn.
    Turn,
    /// A run works: the message steers it.
    Steer,
    /// The run is starting, or waits on a question, a compaction or a checkpoint: nothing can be sent now.
    Blocked,
}

pub fn send_now_mode(state: &RunState) -> SendNowMode {
    match state {
        RunState::Idle
        | RunState::Completed { .. }
        | RunState::Cancelled { .. }
        | RunState::Failed { .. }
        | RunState::PausedUsageLimit { .. } => SendNowMode::Turn,
        RunState::Running { .. } => SendNowMode::Steer,
        // The provider has not confirmed the turn yet: a steer would be refused.
        RunState::Starting { .. }
        | RunState::AwaitingInput { .. }
        | RunState::Compacting { .. }
        | RunState::AwaitingCheckpoint { .. } => SendNowMode::Blocked,
    }
}

/// The turn that sends queued message `q` (drain, "Send now" on an idle thread, resume). What
/// the message does not say stays as the thread has it.
pub fn queued_turn_command(thread_id: &str, q: &QueuedTurn) -> OrchestrationCommand {
    // The mode, model and options shown when it was sent; a provider switch starts here too.
    q.choices.clone().send_turn(
        thread_id.into(),
        q.run_id.clone(),
        q.text.clone(),
        q.attachments.clone(),
        q.sender.clone(),
    )
}

/// Command that sends one queued message now, or None when the thread cannot take it.
/// `can_steer`: the thread's provider can take a message mid-turn
/// (`ProviderCapabilities::can_steer_mid_turn`); when it cannot, the message stays queued.
pub fn send_now_command(
    thread_id: &str,
    q: &QueuedTurn,
    state: &RunState,
    can_steer: bool,
) -> Option<OrchestrationCommand> {
    match send_now_mode(state) {
        SendNowMode::Turn => Some(queued_turn_command(thread_id, q)),
        // A steer carries text only: a message with attachments waits for its own turn, and so
        // does one sent to another provider (the running session cannot take it).
        SendNowMode::Steer
            if can_steer
                && q.attachments.is_empty()
                && !q.text.trim().is_empty()
                && q.choices.provider_instance_id.is_none() =>
        {
            Some(OrchestrationCommand::SteerRun {
                choices: q.choices.clone(),
                thread_id: thread_id.into(),
                steer_id: format!("str_{}", q.run_id),
                text: q.text.clone(),
                decline_pending_request: false,
            })
        }
        _ => None,
    }
}

/// Why "Send now" can't steer the running turn with this message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SendNowBlocked {
    /// The agent takes no message during a turn.
    AgentCannotSteer,
    /// It goes to another provider.
    OtherProvider,
    /// It has files.
    Files,
    /// The turn starts, waits for an answer or compacts.
    NotReady,
}

fn send_now_blocked(q: &QueuedTurn, state: &RunState, can_steer: bool) -> Option<SendNowBlocked> {
    if send_now_command("", q, state, can_steer).is_some() {
        return None;
    }
    Some(if !can_steer {
        SendNowBlocked::AgentCannotSteer
    } else if q.choices.provider_instance_id.is_some() {
        SendNowBlocked::OtherProvider
    } else if !q.attachments.is_empty() {
        SendNowBlocked::Files
    } else {
        SendNowBlocked::NotReady
    })
}

#[derive(Debug, Serialize)]
pub struct QueuedView {
    #[serde(flatten)]
    pub message: QueuedTurn,
    /// Absent: "Send now" works for this message.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub send_now_blocked: Option<SendNowBlocked>,
}

#[derive(Debug, Serialize)]
pub struct QueueView {
    pub queued: Vec<QueuedView>,
    pub send_now: SendNowMode,
    /// `canSendNow`: the thread is idle.
    pub can_send_now: bool,
    /// `canPromoteToSteer`: a run works and a text message can steer it.
    pub can_promote_to_steer: bool,
    /// `isHeld`: messages wait after a stop, a failure or a usage limit ("Queue paused").
    pub is_held: bool,
}

type ApiError = (StatusCode, String);

fn internal(e: impl std::fmt::Display) -> ApiError {
    (StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
}

fn run_state(rt: &FondationRuntime, thread_id: &str) -> Result<RunState, ApiError> {
    let state = rt.store.load_orchestrator_state().map_err(internal)?;
    state
        .threads
        .get(thread_id)
        .map(|t| t.run_state.clone())
        .ok_or((
            StatusCode::NOT_FOUND,
            format!("thread {thread_id} not found"),
        ))
}

/// The thread's provider can take a message mid-turn.
pub(crate) fn thread_can_steer(rt: &FondationRuntime, thread_id: &str) -> bool {
    rt.thread_provider(thread_id)
        .and_then(|pid| rt.providers.get(&pid))
        .is_some_and(|a| a.capabilities().can_steer_mid_turn)
}

/// Idempotency key of a "Send now" / "Resume" dispatch: a new turn shares the drain's key, so
/// the drain and a click never start the same queued message twice (B12).
fn send_key(command: &OrchestrationCommand, run_id: &str) -> String {
    match command {
        OrchestrationCommand::SendTurn { .. } => crate::turn_effects::queued_send_key(run_id),
        _ => format!("queue_send_now_{run_id}"),
    }
}

async fn api_list(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<QueueView>, ApiError> {
    let state = run_state(&rt, &thread_id)?;
    let mut mode = send_now_mode(&state);
    let can_steer = thread_can_steer(&rt, &thread_id);
    if mode == SendNowMode::Steer && !can_steer {
        mode = SendNowMode::Blocked;
    }
    let queued = rt.store.list_queued_turns(&thread_id).map_err(internal)?;
    let is_held = queue_held(&state, queued.len());
    let mut queued: Vec<QueuedView> = queued
        .into_iter()
        .map(|q| QueuedView {
            send_now_blocked: send_now_blocked(&q, &state, can_steer),
            message: q,
        })
        .collect();
    // A bot takes its messages itself, one after the other.
    let for_bot = crate::bot_queue::waiting(&rt, &thread_id);
    queued.extend(for_bot.into_iter().map(|q| QueuedView {
        send_now_blocked: Some(SendNowBlocked::AgentCannotSteer),
        message: q,
    }));
    Ok(Json(QueueView {
        is_held,
        queued,
        send_now: mode,
        can_send_now: mode == SendNowMode::Turn,
        can_promote_to_steer: mode == SendNowMode::Steer,
    }))
}

async fn api_remove(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, run_id)): AxumPath<(String, String)>,
) -> Result<StatusCode, ApiError> {
    match rt
        .store
        .take_queued_turn(&thread_id, &run_id)
        .map_err(internal)?
    {
        Some(_) => {
            rt.publish_queue_change(&thread_id);
            Ok(StatusCode::NO_CONTENT)
        }
        None if crate::bot_queue::remove(&rt, &thread_id, &run_id) => Ok(StatusCode::NO_CONTENT),
        None => Err((StatusCode::NOT_FOUND, "queued message not found".into())),
    }
}

#[derive(Debug, Deserialize)]
struct EditBody {
    text: String,
    #[serde(default)]
    attachments: Option<Vec<String>>,
}

async fn api_edit(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, run_id)): AxumPath<(String, String)>,
    Json(body): Json<EditBody>,
) -> Result<StatusCode, ApiError> {
    let keeps_files = match &body.attachments {
        Some(keep) => !keep.is_empty(),
        None => rt
            .store
            .list_queued_turns(&thread_id)
            .map_err(internal)?
            .into_iter()
            .chain(crate::bot_queue::waiting(&rt, &thread_id))
            .any(|q| q.run_id == run_id && !q.attachments.is_empty()),
    };
    if body.text.trim().is_empty() && !keeps_files {
        return Err((StatusCode::BAD_REQUEST, "empty message".into()));
    }
    if rt
        .store
        .update_queued_turn(&thread_id, &run_id, &body.text, body.attachments.as_deref())
        .map_err(internal)?
        || crate::bot_queue::edit(
            &rt,
            &thread_id,
            &run_id,
            &body.text,
            body.attachments.as_deref(),
        )
    {
        rt.publish_queue_change(&thread_id); // the other devices show the new text (#16)
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err((StatusCode::NOT_FOUND, "queued message not found".into()))
    }
}

#[derive(Debug, Deserialize)]
struct MoveBody {
    before_run_id: Option<String>,
}

async fn api_move(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, run_id)): AxumPath<(String, String)>,
    Json(body): Json<MoveBody>,
) -> Result<StatusCode, ApiError> {
    if rt
        .store
        .move_queued_turn(&thread_id, &run_id, body.before_run_id.as_deref())
        .map_err(internal)?
    {
        rt.publish_queue_change(&thread_id);
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err((
            StatusCode::NOT_FOUND,
            "Could not save the queued message".into(),
        ))
    }
}

async fn api_send_now(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, run_id)): AxumPath<(String, String)>,
) -> Result<StatusCode, ApiError> {
    let state = run_state(&rt, &thread_id)?;
    let queued = rt.store.list_queued_turns(&thread_id).map_err(internal)?;
    let q = queued
        .into_iter()
        .find(|q| q.run_id == run_id)
        .ok_or((StatusCode::NOT_FOUND, "queued message not found".into()))?;
    let command = send_now_command(&thread_id, &q, &state, thread_can_steer(&rt, &thread_id))
        .ok_or((StatusCode::CONFLICT, "Could not send queued message".into()))?;
    // Send first, then take it out: a failed send leaves the message in the queue.
    rt.dispatch(CommandEnvelope {
        idempotency_key: send_key(&command, &run_id),
        command,
    })
    .map_err(|e| (StatusCode::CONFLICT, e))?;
    rt.store
        .take_queued_turn(&thread_id, &run_id)
        .map_err(internal)?;
    rt.publish_queue_change(&thread_id);
    Ok(StatusCode::NO_CONTENT)
}

async fn api_resume(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<StatusCode, ApiError> {
    let state = run_state(&rt, &thread_id)?;
    if matches!(state, RunState::PausedUsageLimit { .. }) {
        return Err((StatusCode::CONFLICT, USAGE_LIMIT_HOLDS_QUEUE.into()));
    }
    let queued = rt.store.list_queued_turns(&thread_id).map_err(internal)?;
    if !queue_held(&state, queued.len()) {
        return Err((StatusCode::CONFLICT, "The queue is not paused.".into()));
    }
    let q = queued.into_iter().next().ok_or((
        StatusCode::CONFLICT,
        "No messages waiting in this queue.".into(),
    ))?;
    let command = send_now_command(&thread_id, &q, &state, thread_can_steer(&rt, &thread_id))
        .ok_or((StatusCode::CONFLICT, "Could not resume queue".into()))?;
    rt.dispatch(CommandEnvelope {
        idempotency_key: send_key(&command, &q.run_id),
        command,
    })
    .map_err(|e| (StatusCode::CONFLICT, e))?;
    rt.store
        .take_queued_turn(&thread_id, &q.run_id)
        .map_err(internal)?;
    rt.publish_queue_change(&thread_id);
    Ok(StatusCode::NO_CONTENT)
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

    fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        // `replay` can steer mid-turn: "Send now" on a working thread promotes to a steer.
        let reg = ProviderRegistry::default();
        reg.register(Arc::new(fondation_providers::ReplayAdapter::new("replay")));
        FondationRuntime::new(id, store, assets, Arc::new(reg), 0)
    }

    fn commit(rt: &FondationRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    /// Thread t1 (provider replay) with a running turn and three queued follow-ups q1, q2, q3.
    fn seed(rt: &FondationRuntime) {
        commit(
            rt,
            "k1",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path: "/tmp/f".into(),
            },
        );
        commit(
            rt,
            "k2",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Queue".into(),
                provider_instance_id: "replay".into(),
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
        commit(
            rt,
            "k3",
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "first".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        );
        commit(
            rt,
            "k4",
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
        );
        for (i, text) in ["one", "two", "three"].iter().enumerate() {
            commit(
                rt,
                &format!("kq{i}"),
                OrchestrationCommand::QueueTurn {
                    choices: Default::default(),
                    thread_id: "t1".into(),
                    run_id: format!("q{}", i + 1),
                    text: (*text).into(),
                    attachments: vec![],
                    sender: (i == 1).then(|| fondation_protocol::QueuedSender {
                        attribution: "app".into(),
                        label: None,
                        thread_id: None,
                        task_id: None,
                    }),
                },
            );
        }
    }

    async fn call(
        rt: &Arc<FondationRuntime>,
        method: &str,
        uri: &str,
        body: Option<&str>,
    ) -> (StatusCode, String) {
        let app = turn_queue_router().with_state(Arc::clone(rt));
        let mut req = Request::builder().method(method).uri(uri);
        if body.is_some() {
            req = req.header("content-type", "application/json");
        }
        let res = app
            .oneshot(
                req.body(Body::from(body.unwrap_or("").to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();
        let status = res.status();
        let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
        (status, String::from_utf8_lossy(&bytes).into_owned())
    }

    fn queued_ids(rt: &FondationRuntime) -> Vec<String> {
        rt.store
            .list_queued_turns("t1")
            .unwrap()
            .into_iter()
            .map(|q| q.run_id)
            .collect()
    }

    #[tokio::test]
    async fn lists_the_queue_in_send_order_with_steer_mode_while_working() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let (s, body) = call(&rt, "GET", "/api/threads/t1/queue", None).await;
        assert_eq!(s, StatusCode::OK);
        let v: serde_json::Value = serde_json::from_str(&body).unwrap();
        let texts: Vec<&str> = v["queued"]
            .as_array()
            .unwrap()
            .iter()
            .map(|q| q["text"].as_str().unwrap())
            .collect();
        assert_eq!(texts, ["one", "two", "three"]);
        assert_eq!(v["send_now"], "steer");
        assert_eq!(v["can_promote_to_steer"], true);
        assert_eq!(v["can_send_now"], false);
        assert_eq!(
            call(&rt, "GET", "/api/threads/nope/queue", None).await.0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn remove_takes_the_message_out_and_updates_the_count() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        assert_eq!(
            rt.store.load_orchestrator_state().unwrap().threads["t1"].queued_turns,
            3
        );
        assert_eq!(
            call(&rt, "DELETE", "/api/threads/t1/queue/q2", None)
                .await
                .0,
            StatusCode::NO_CONTENT
        );
        assert_eq!(queued_ids(&rt), ["q1", "q3"]);
        assert_eq!(
            rt.store.load_orchestrator_state().unwrap().threads["t1"].queued_turns,
            2
        );
        assert_eq!(
            call(&rt, "DELETE", "/api/threads/t1/queue/q2", None)
                .await
                .0,
            StatusCode::NOT_FOUND
        );
    }

    #[tokio::test]
    async fn edit_and_move_keep_the_queue_consistent() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        assert_eq!(
            call(
                &rt,
                "PATCH",
                "/api/threads/t1/queue/q1",
                Some(r#"{"text":"one, edited"}"#)
            )
            .await
            .0,
            StatusCode::NO_CONTENT
        );
        assert_eq!(
            call(
                &rt,
                "PATCH",
                "/api/threads/t1/queue/q1",
                Some(r#"{"text":"  "}"#)
            )
            .await
            .0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            rt.store.list_queued_turns("t1").unwrap()[0].text,
            "one, edited"
        );
        // Move up: q3 before q2.
        assert_eq!(
            call(
                &rt,
                "POST",
                "/api/threads/t1/queue/q3/move",
                Some(r#"{"before_run_id":"q2"}"#)
            )
            .await
            .0,
            StatusCode::NO_CONTENT
        );
        assert_eq!(queued_ids(&rt), ["q1", "q3", "q2"]);
        // Move down to the end.
        assert_eq!(
            call(
                &rt,
                "POST",
                "/api/threads/t1/queue/q1/move",
                Some(r#"{"before_run_id":null}"#)
            )
            .await
            .0,
            StatusCode::NO_CONTENT
        );
        assert_eq!(queued_ids(&rt), ["q3", "q2", "q1"]);
        assert_eq!(
            rt.store.load_orchestrator_state().unwrap().threads["t1"].queued_turns,
            3
        );
    }

    /// #16: the other devices read the queue again after an edit and after a move.
    #[tokio::test]
    async fn an_edit_and_a_move_are_told_to_every_device() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let mut events = rt.events_tx.subscribe();
        for (method, uri, body) in [
            (
                "PATCH",
                "/api/threads/t1/queue/q1",
                r#"{"text":"one, edited"}"#,
            ),
            (
                "POST",
                "/api/threads/t1/queue/q3/move",
                r#"{"before_run_id":"q2"}"#,
            ),
        ] {
            assert_eq!(
                call(&rt, method, uri, Some(body)).await.0,
                StatusCode::NO_CONTENT
            );
            assert!(events.try_recv().is_ok(), "{method} {uri} told nobody");
        }
    }

    #[tokio::test]
    async fn send_now_steers_the_live_run_and_leaves_the_rest_queued() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        // Running turn -> promote to steer.
        let (s, _) = call(&rt, "POST", "/api/threads/t1/queue/q2/send-now", None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        assert_eq!(queued_ids(&rt), ["q1", "q3"]);
        assert_eq!(
            rt.store.load_orchestrator_state().unwrap().threads["t1"].queued_turns,
            2
        );
        let st = rt.store.load_orchestrator_state().unwrap();
        match &st.threads["t1"].run_state {
            RunState::Running { pending_steers, .. } => assert_eq!(pending_steers[0].text, "two"),
            other => panic!("expected a running turn with the steer, got {other:?}"),
        }
    }

    /// B4, B12: a completed thread whose drain was lost shows its queue as held, "Resume
    /// queue" sends the next message, and a late drain never starts it a second time.
    #[tokio::test]
    async fn a_completed_thread_with_a_queue_resumes_once() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        for (key, cmd) in [
            (
                "done_r1",
                OrchestrationCommand::ProviderTurnCompleted {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                },
            ),
            (
                "cp_r1",
                OrchestrationCommand::CheckpointCaptured {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                    checkpoint_id: "cp1".into(),
                    git_ref: "none".into(),
                    added: 0,
                    removed: 0,
                },
            ),
        ] {
            commit(&rt, key, cmd);
        }
        let (_, body) = call(&rt, "GET", "/api/threads/t1/queue", None).await;
        let v: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["is_held"], true);
        let (s, _) = call(&rt, "POST", "/api/threads/t1/queue/resume", None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        assert_eq!(queued_ids(&rt), ["q2", "q3"]);
        let state = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            fondation_orchestrator::current_run_id(&state.threads["t1"].run_state),
            Some("q1")
        );
        // The drain the restart lost, arriving late: the thread works, nothing else starts.
        assert!(!rt.drain_turn_queue("t1"));
        assert_eq!(queued_ids(&rt), ["q2", "q3"]);
        // The same queued message sent again by a second click is answered by its receipt.
        assert!(
            rt.store
                .get_receipt(&crate::turn_effects::queued_send_key("q1"))
                .unwrap()
                .is_some()
        );
    }

    #[test]
    fn send_now_starts_a_turn_on_the_thread_provider_when_idle() {
        let q = QueuedTurn {
            run_id: "q1".into(),
            text: "hi".into(),
            attachments: vec![],
            queued_at_ms: 0,
            sender: None,
            choices: Default::default(),
        };
        match send_now_command("t1", &q, &RunState::Idle, false) {
            Some(OrchestrationCommand::SendTurn {
                run_id,
                provider_instance_id,
                model_id,
                ..
            }) => {
                assert_eq!(run_id, "q1");
                assert!(provider_instance_id.is_none() && model_id.is_none());
            }
            other => panic!("expected SendTurn, got {other:?}"),
        }
        let waiting = RunState::Compacting {
            run_id: "r".into(),
            fork_session_id: "f".into(),
            started_at_ms: 0,
            resume_state: None,
        };
        assert!(send_now_command("t1", &q, &waiting, true).is_none());
        // A provider that cannot take a message mid-turn: the message stays queued.
        let running = RunState::Running {
            run_id: "r".into(),
            started_at_ms: 0,
            pending_steers: vec![],
        };
        assert!(send_now_command("t1", &q, &running, false).is_none());
        assert!(matches!(
            send_now_command("t1", &q, &running, true),
            Some(OrchestrationCommand::SteerRun { .. })
        ));
    }

    #[tokio::test]
    async fn a_stopped_run_pauses_the_queue_until_resume_and_shows_the_sender() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let (_, body) = call(&rt, "GET", "/api/threads/t1/queue", None).await;
        let v: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["is_held"], false);
        assert!(v["queued"][0].get("sender").is_none());
        assert_eq!(v["queued"][1]["sender"]["attribution"], "app");
        // Working: nothing to resume.
        assert_eq!(
            call(&rt, "POST", "/api/threads/t1/queue/resume", None)
                .await
                .0,
            StatusCode::CONFLICT
        );
        commit(
            &rt,
            "kc",
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user".into(),
            },
        );
        let (_, body) = call(&rt, "GET", "/api/threads/t1/queue", None).await;
        let v: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["is_held"], true);
        assert_eq!(v["can_send_now"], true);
        assert_eq!(
            call(&rt, "POST", "/api/threads/t1/queue/resume", None)
                .await
                .0,
            StatusCode::NO_CONTENT
        );
        assert_eq!(queued_ids(&rt), ["q2", "q3"]);
        assert!(!queue_held(
            &rt.store.load_orchestrator_state().unwrap().threads["t1"].run_state,
            2
        ));
    }

    #[tokio::test]
    async fn edit_can_drop_attachments_of_a_queued_message() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let file = |h: &str| fondation_protocol::AssetRef {
            hash_blake3: h.into(),
            filename: format!("{h}.png"),
            mime: "image/png".into(),
            size_bytes: 3,
        };
        commit(
            &rt,
            "kqa",
            OrchestrationCommand::QueueTurn {
                choices: Default::default(),
                thread_id: "t1".into(),
                run_id: "q4".into(),
                text: String::new(),
                attachments: vec![file("a"), file("b")],
                sender: None,
            },
        );
        let body = r#"{"text":"","attachments":["b"]}"#;
        assert_eq!(
            call(&rt, "PATCH", "/api/threads/t1/queue/q4", Some(body))
                .await
                .0,
            StatusCode::NO_CONTENT
        );
        let q = rt
            .store
            .list_queued_turns("t1")
            .unwrap()
            .into_iter()
            .find(|q| q.run_id == "q4")
            .unwrap();
        assert_eq!(q.attachments, vec![file("b")]);
        // Nothing left to send: refused.
        let empty = r#"{"text":" ","attachments":[]}"#;
        assert_eq!(
            call(&rt, "PATCH", "/api/threads/t1/queue/q4", Some(empty))
                .await
                .0,
            StatusCode::BAD_REQUEST
        );
    }

    #[test]
    fn a_usage_limit_keeps_the_queue_paused() {
        let limited = RunState::PausedUsageLimit {
            run_id: "r".into(),
            reset_at_ms: 0,
            auto_resume: true,
            snoozed: false,
            delivered_steers: vec![],
        };
        assert!(queue_held(&limited, 1));
        assert!(!queue_held(&limited, 0));
    }

    /// Questions: the flag survives the wire and old items read as single choice.
    #[test]
    fn question_multi_select_field_defaults_to_single_choice() {
        use fondation_protocol::TurnItemKind;
        let old = r#"{"type":"user_input_request","request_id":"a","prompt":"p","options":["x"],"answer":null}"#;
        match serde_json::from_str::<TurnItemKind>(old).unwrap() {
            TurnItemKind::UserInputRequest { multi_select, .. } => assert!(!multi_select),
            other => panic!("unexpected {other:?}"),
        }
        let multi = TurnItemKind::UserInputRequest {
            request_id: "b".into(),
            prompt: "Platforms?".into(),
            options: vec!["iOS".into(), "macOS".into()],
            answer: None,
            answer_attachments: vec![],
            multi_select: true,
            questions: vec![],
            answers: Default::default(),
            dismissible: false,
        };
        let json = serde_json::to_value(&multi).unwrap();
        assert_eq!(json["multi_select"], true);
        assert_eq!(serde_json::from_value::<TurnItemKind>(json).unwrap(), multi);
    }
}
