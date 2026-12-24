//! Follow-up messages over HTTP (#11): the apps send a message typed during a running turn here,
//! and the daemon picks Queue or Steer ([`crate::follow_up::route`]).
//!
//! - `POST /api/threads/{thread_id}/followup` `{ client_msg_id, text, attachments?, mode?,
//!   provider_instance_id?, model_id?, runtime_mode?, interaction_mode?, model_options? }` routes
//!   and sends the message. `mode`: `auto` (default, follows the `follow_up_mode` setting),
//!   `queue` or `steer`. The last five are what the composer showed: a queued message runs with
//!   them, and an absent one stays as the thread has it. Answers the [`FollowUpRecord`]. On an
//!   idle thread the message simply starts a turn (`started_turn`).
//! - `GET /api/threads/{thread_id}/followups` lists the recent decisions, newest last, for the
//!   "Steered" / "Queued" labels.
//! - `POST /api/threads/{thread_id}/followups/{client_msg_id}/switch` the one-tap switch. Queued:
//!   the message steers the running turn now (as "Send now"). Steered: the agent has read it, so
//!   a copy is queued to run after this turn ("Also run after this turn").
//!
//! The queued message's run id is the `client_msg_id`; a steer's id is `str_<client_msg_id>`.

use std::sync::Arc;
use std::time::Instant;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_protocol::{
    AssetRef, CommandEnvelope, OrchestrationCommand, QueuedSender, RunState, TurnChoices,
};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;
use crate::follow_up::{
    DecidedBy, FollowUpInput, FollowUpRouting, REASON_NOT_READY, REASON_YOU_CHOSE, RequestedMode,
    RoutedMode, route,
};
use crate::turn_queue::{send_now_command, thread_can_steer};

/// Decisions kept per thread for the labels.
const KEEP: usize = 50;

pub fn follow_up_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/threads/{thread_id}/followup", post(api_follow_up))
        .route("/api/threads/{thread_id}/followups", get(api_list))
        .route(
            "/api/threads/{thread_id}/followups/{client_msg_id}/switch",
            post(api_switch),
        )
}

/// One routed message, as the labels show it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FollowUpRecord {
    pub client_msg_id: String,
    #[serde(flatten)]
    pub routing: FollowUpRouting,
    /// The message text: the app finds the steered row by it (a steer row has no client id).
    pub text: String,
    pub at_ms: i64,
    /// A steered message the user also queued ("Also run after this turn").
    #[serde(default)]
    pub also_queued: bool,
    /// The thread was idle: the message started its own turn, nothing to label.
    #[serde(default)]
    pub started_turn: bool,
    /// What the message was sent with, for the copy that runs after the turn.
    #[serde(default, skip_serializing_if = "TurnChoices::is_empty")]
    pub choices: TurnChoices,
}

type ApiError = (StatusCode, String);

fn internal(e: impl std::fmt::Display) -> ApiError {
    (StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
}

fn key(thread_id: &str) -> String {
    format!("follow_up_routes/{thread_id}")
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

pub fn load_records(rt: &FondationRuntime, thread_id: &str) -> Vec<FollowUpRecord> {
    rt.store
        .get_kv(&key(thread_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// Adds or replaces the record with the same `client_msg_id`, keeping the last [`KEEP`].
fn save_record(
    rt: &FondationRuntime,
    thread_id: &str,
    rec: FollowUpRecord,
) -> Result<(), ApiError> {
    rt.store
        .update_kv(&key(thread_id), now_ms(), |cur| {
            let mut list: Vec<FollowUpRecord> = cur
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default();
            list.retain(|r| r.client_msg_id != rec.client_msg_id);
            list.push(rec);
            let extra = list.len().saturating_sub(KEEP);
            list.drain(..extra);
            let v = serde_json::to_value(&list).map_err(fondation_store::StoreError::from)?;
            Ok::<_, fondation_store::StoreError>((v, ()))
        })
        .map_err(internal)
}

fn thread_state(rt: &FondationRuntime, thread_id: &str) -> Result<RunState, ApiError> {
    let state = rt.store.load_orchestrator_state().map_err(internal)?;
    let thread = state.threads.get(thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))?;
    Ok(thread.run_state.clone())
}

fn is_idle(state: &RunState) -> bool {
    matches!(
        state,
        RunState::Idle
            | RunState::Completed { .. }
            | RunState::Cancelled { .. }
            | RunState::Failed { .. }
    )
}

/// A message of an agent's chat to another one (#28): the same routing as the apps', where an
/// agent's message always waits for its own turn (owner decision 6 of #11). An idle chat starts
/// with it at once.
pub(crate) fn send_from_agent(
    rt: &FondationRuntime,
    thread_id: &str,
    text: &str,
    sender: QueuedSender,
) -> Result<FollowUpRecord, String> {
    let state = thread_state(rt, thread_id).map_err(|e| e.1)?;
    let id = format!("run_{}", uuid::Uuid::now_v7().simple());
    let rec = FollowUpRecord {
        client_msg_id: id.clone(),
        routing: route(
            &FollowUpInput {
                requested: RequestedMode::Auto,
                setting: Default::default(),
                text,
                has_attachments: false,
                switches_provider: false,
                from_agent: true,
                can_steer: thread_can_steer(rt, thread_id),
                state: &state,
            },
            None,
        ),
        text: text.to_string(),
        at_ms: now_ms(),
        also_queued: false,
        started_turn: is_idle(&state),
        choices: Default::default(),
    };
    dispatch(
        rt,
        format!("followup_{id}"),
        OrchestrationCommand::QueueTurn {
            choices: Default::default(),
            thread_id: thread_id.into(),
            run_id: id,
            text: text.into(),
            attachments: vec![],
            sender: Some(sender),
        },
    )?;
    if !rec.started_turn {
        save_record(rt, thread_id, rec.clone()).map_err(|e| e.1)?;
    }
    Ok(rec)
}

fn queue_command(
    thread_id: &str,
    run_id: &str,
    text: &str,
    attachments: Vec<AssetRef>,
    choices: TurnChoices,
) -> OrchestrationCommand {
    OrchestrationCommand::QueueTurn {
        choices,
        thread_id: thread_id.into(),
        run_id: run_id.into(),
        text: text.into(),
        attachments,
        sender: None,
    }
}

fn dispatch(
    rt: &FondationRuntime,
    key: String,
    command: OrchestrationCommand,
) -> Result<(), String> {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key,
        command,
    })
    .map(|_| ())
}

#[derive(Debug, Deserialize)]
struct FollowUpBody {
    client_msg_id: String,
    text: String,
    #[serde(default)]
    attachments: Vec<AssetRef>,
    #[serde(default)]
    mode: RequestedMode,
    #[serde(flatten)]
    choices: TurnChoices,
}

async fn api_follow_up(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<FollowUpBody>,
) -> Result<Json<FollowUpRecord>, ApiError> {
    let started = Instant::now();
    if body.client_msg_id.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "missing client_msg_id".into()));
    }
    if body.text.trim().is_empty() && body.attachments.is_empty() {
        return Err((StatusCode::BAD_REQUEST, "empty message".into()));
    }
    let state = thread_state(&rt, &thread_id)?;
    let id = body.client_msg_id.clone();
    if is_idle(&state) {
        // Nothing runs: the message is a plain turn (QueueTurn starts it at once).
        dispatch(
            &rt,
            format!("followup_{id}"),
            queue_command(
                &thread_id,
                &id,
                &body.text,
                body.attachments,
                body.choices.clone(),
            ),
        )
        .map_err(|e| (StatusCode::CONFLICT, e))?;
        return Ok(Json(FollowUpRecord {
            client_msg_id: id,
            routing: FollowUpRouting {
                mode: RoutedMode::Queue,
                decided_by: DecidedBy::Rule,
                reason: "the thread was idle".into(),
            },
            text: body.text,
            at_ms: now_ms(),
            also_queued: false,
            started_turn: true,
            choices: body.choices,
        }));
    }
    let setting = rt
        .store
        .get_settings()
        .map_err(internal)?
        .follow_up_mode
        .unwrap_or_default();
    let thread_provider = rt.thread_provider(&thread_id);
    let switches_provider = body
        .choices
        .provider_instance_id
        .as_deref()
        .is_some_and(|p| !p.is_empty() && Some(p) != thread_provider.as_deref());
    let mut routing = route(
        &FollowUpInput {
            requested: body.mode,
            setting,
            text: &body.text,
            has_attachments: !body.attachments.is_empty(),
            switches_provider,
            from_agent: false,
            can_steer: thread_can_steer(&rt, &thread_id),
            state: &state,
        },
        None,
    );
    if routing.mode == RoutedMode::Steer {
        let steer = OrchestrationCommand::SteerRun {
            choices: body.choices.clone(),
            thread_id: thread_id.clone(),
            steer_id: format!("str_{id}"),
            text: body.text.clone(),
            decline_pending_request: false,
        };
        if dispatch(&rt, format!("followup_{id}"), steer).is_err() {
            // The run moved on between the read and the send (it ended or started compacting).
            routing = FollowUpRouting {
                mode: RoutedMode::Queue,
                decided_by: DecidedBy::Rule,
                reason: REASON_NOT_READY.into(),
            };
        }
    }
    if routing.mode == RoutedMode::Queue {
        dispatch(
            &rt,
            format!("followup_q_{id}"),
            queue_command(
                &thread_id,
                &id,
                &body.text,
                body.attachments,
                body.choices.clone(),
            ),
        )
        .map_err(|e| (StatusCode::CONFLICT, e))?;
    }
    tracing::info!(
        thread_id,
        mode = ?routing.mode,
        decided_by = ?routing.decided_by,
        latency_ms = started.elapsed().as_millis() as u64,
        "follow_up_routed"
    );
    let rec = FollowUpRecord {
        client_msg_id: id,
        routing,
        text: body.text,
        at_ms: now_ms(),
        also_queued: false,
        started_turn: false,
        choices: body.choices,
    };
    save_record(&rt, &thread_id, rec.clone())?;
    Ok(Json(rec))
}

/// What the copy of steered message `rec` runs with: its own choices. When the person sent
/// something after it, or its turn is over, the copy has no more access than the thread has now.
fn copy_choices(
    rt: &FondationRuntime,
    thread_id: &str,
    rec: &FollowUpRecord,
) -> Result<TurnChoices, ApiError> {
    let state = rt.store.load_orchestrator_state().map_err(internal)?;
    let mut choices = rec.choices.clone();
    if let Some(t) = state.threads.get(thread_id)
        && (is_idle(&t.run_state)
            || load_records(rt, thread_id)
                .iter()
                .any(|r| r.at_ms > rec.at_ms))
    {
        choices.runtime_mode = choices.runtime_mode.map(|m| m.min(t.runtime_mode));
    }
    Ok(choices)
}

async fn api_list(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Json<Vec<FollowUpRecord>> {
    Json(load_records(&rt, &thread_id))
}

async fn api_switch(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, client_msg_id)): AxumPath<(String, String)>,
) -> Result<Json<FollowUpRecord>, ApiError> {
    let mut rec = load_records(&rt, &thread_id)
        .into_iter()
        .find(|r| r.client_msg_id == client_msg_id)
        .ok_or((StatusCode::NOT_FOUND, "message not found".into()))?;
    let state = thread_state(&rt, &thread_id)?;
    match rec.routing.mode {
        RoutedMode::Queue => {
            // Queued to Steer: the "Send now" of the queue, offered while the run can read it.
            let q = rt
                .store
                .list_queued_turns(&thread_id)
                .map_err(internal)?
                .into_iter()
                .find(|q| q.run_id == client_msg_id)
                .ok_or((
                    StatusCode::CONFLICT,
                    "This message already started its own turn.".into(),
                ))?;
            let command =
                send_now_command(&thread_id, &q, &state, thread_can_steer(&rt, &thread_id))
                    .filter(|c| matches!(c, OrchestrationCommand::SteerRun { .. }))
                    .ok_or((
                        StatusCode::CONFLICT,
                        "The running turn can't read this message now.".into(),
                    ))?;
            dispatch(&rt, format!("queue_send_now_{client_msg_id}"), command)
                .map_err(|e| (StatusCode::CONFLICT, e))?;
            rt.store
                .take_queued_turn(&thread_id, &client_msg_id)
                .map_err(internal)?;
            rt.publish_queue_change(&thread_id);
            rec.routing = FollowUpRouting {
                mode: RoutedMode::Steer,
                decided_by: DecidedBy::User,
                reason: REASON_YOU_CHOSE.into(),
            };
        }
        RoutedMode::Steer => {
            // The agent has read it (Claude and Codex take a steer within a second): queue a copy.
            if rec.also_queued {
                return Err((StatusCode::CONFLICT, "Already queued.".into()));
            }
            let run_id = format!("{client_msg_id}_again");
            let choices = copy_choices(&rt, &thread_id, &rec)?;
            dispatch(
                &rt,
                format!("followup_q_{run_id}"),
                queue_command(&thread_id, &run_id, &rec.text, vec![], choices),
            )
            .map_err(|e| (StatusCode::CONFLICT, e))?;
            rec.also_queued = true;
        }
    }
    tracing::info!(thread_id, mode = ?rec.routing.mode, also_queued = rec.also_queued, "follow_up_switched");
    save_record(&rt, &thread_id, rec.clone())?;
    Ok(Json(rec))
}

#[cfg(test)]
#[path = "follow_up_api_tests.rs"]
mod tests;
