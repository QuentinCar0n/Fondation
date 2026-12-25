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
    AssetRef, CommandEnvelope, DomainEvent, OrchestrationCommand, QueuedSender, QueuedTurn,
    RunState, TurnChoices,
};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;
use crate::follow_up::{
    DecidedBy, FollowUpInput, FollowUpRouting, REASON_AGENT, REASON_CORRECTS_WAITING,
    REASON_NOT_READY, REASON_PROVIDER_SWITCH, REASON_YOU_CHOSE, RequestedMode, RoutedMode, route,
    route_once_running,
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
    /// The agent did not read this steered message: a copy of it went to the queue.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub undelivered: bool,
    /// The message waits for a turn that is starting: the turn reads it once it runs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub held: Option<HeldSteer>,
}

/// A message sent while a turn starts, for that turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeldSteer {
    pub run_id: String,
    pub routing: FollowUpRouting,
}

type ApiError = (StatusCode, String);

fn internal(e: impl std::fmt::Display) -> ApiError {
    (StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
}

/// End of the run id of a steer that went back to the queue (`unread_steers.rs`).
const UNREAD_SUFFIX: &str = "_unread";

fn key(thread_id: &str) -> String {
    format!("{}{thread_id}", fondation_store::FOLLOW_UPS_KEY)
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

/// Adds `rec`, or replaces the one with the same `client_msg_id`. Keeps the last [`KEEP`].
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
            match list
                .iter_mut()
                .find(|r| r.client_msg_id == rec.client_msg_id)
            {
                Some(known) => *known = rec,
                None => list.push(rec),
            }
            let extra = list.len().saturating_sub(KEEP);
            list.drain(..extra);
            let v = serde_json::to_value(&list).map_err(fondation_store::StoreError::from)?;
            Ok::<_, fondation_store::StoreError>((v, ()))
        })
        .map_err(internal)
}

/// The message a correction is about when it is not the running turn: the last one of the person,
/// while it waits in the queue. One held for the turn that starts is for that turn.
fn waiting_message(rt: &FondationRuntime, thread_id: &str) -> Option<String> {
    let last = load_records(rt, thread_id)
        .into_iter()
        .rev()
        .find(|r| r.routing.reason != REASON_AGENT)?;
    let waits = last.routing.mode == RoutedMode::Queue
        && last.held.is_none()
        && rt
            .store
            .list_queued_turns(thread_id)
            .ok()?
            .iter()
            .any(|q| q.run_id == last.client_msg_id);
    waits.then_some(last.client_msg_id)
}

/// Puts queued message `run_id` right behind the one it corrects.
fn place_behind(rt: &FondationRuntime, thread_id: &str, run_id: &str, corrected: &str) {
    let Ok(queue) = rt.store.list_queued_turns(thread_id) else {
        return;
    };
    let next = queue
        .iter()
        .skip_while(|q| q.run_id != corrected)
        .nth(1)
        .filter(|q| q.run_id != run_id);
    if let Some(next) = next {
        let _ = rt
            .store
            .move_queued_turn(thread_id, run_id, Some(&next.run_id));
        rt.publish_queue_change(thread_id);
    }
}

/// Turn `run_id` runs: it reads the messages that were sent for it while it started, in order.
pub(crate) fn deliver_held(rt: &FondationRuntime, thread_id: &str, run_id: &str) {
    for mut rec in load_records(rt, thread_id) {
        let Some(held) = rec.held.take_if(|h| h.run_id == run_id) else {
            continue;
        };
        // Removed from the queue meanwhile, or sent with another provider: nothing to steer.
        if send_queued_as_steer(rt, thread_id, &mut rec).is_ok() {
            rec.routing = held.routing;
            tracing::info!(thread_id, "follow_up_held_steered");
        }
        let _ = save_record(rt, thread_id, rec);
    }
}

/// Keeps the records true to the queue: a steer the agent did not read, and a message sent as an
/// ordinary turn that waits because it goes to another provider.
pub(crate) fn on_event(rt: &FondationRuntime, event: &DomainEvent) {
    let DomainEvent::TurnQueued {
        thread_id, queued, ..
    } = event
    else {
        return;
    };
    if queued.run_id.ends_with(UNREAD_SUFFIX) {
        mark_undelivered(rt, thread_id, &queued.run_id);
    } else if queued.sender.is_none() && queued.choices.provider_instance_id.is_some() {
        record_provider_switch(rt, thread_id, queued);
    }
}

/// Steer `run_id` went back to the queue.
fn mark_undelivered(rt: &FondationRuntime, thread_id: &str, run_id: &str) {
    let id = run_id
        .strip_prefix("str_")
        .and_then(|r| r.strip_suffix(UNREAD_SUFFIX));
    let rec = load_records(rt, thread_id)
        .into_iter()
        .find(|r| Some(r.client_msg_id.as_str()) == id && r.routing.mode == RoutedMode::Steer);
    if let Some(rec) = rec {
        let undelivered = FollowUpRecord {
            undelivered: true,
            ..rec
        };
        let _ = save_record(rt, thread_id, undelivered);
    }
}

fn record_provider_switch(rt: &FondationRuntime, thread_id: &str, q: &QueuedTurn) {
    if load_records(rt, thread_id)
        .iter()
        .any(|r| r.client_msg_id == q.run_id)
    {
        return;
    }
    let rec = FollowUpRecord {
        client_msg_id: q.run_id.clone(),
        routing: FollowUpRouting {
            mode: RoutedMode::Queue,
            decided_by: DecidedBy::Rule,
            reason: REASON_PROVIDER_SWITCH.into(),
        },
        text: q.text.clone(),
        at_ms: now_ms(),
        also_queued: false,
        started_turn: false,
        choices: q.choices.clone(),
        undelivered: false,
        held: None,
    };
    let _ = save_record(rt, thread_id, rec);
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
    // The same answer as the apps get for a chat that moved to another machine.
    if let Some((_, why)) = crate::thread_handoff::message_refusal(rt, thread_id) {
        return Err(why);
    }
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
                last_message_waits: false,
                state: &state,
            },
            None,
        ),
        text: text.to_string(),
        at_ms: now_ms(),
        also_queued: false,
        started_turn: is_idle(&state),
        choices: Default::default(),
        undelivered: false,
        held: None,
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

/// A send the orchestrator refused: 409, or 503 while the daemon restarts (the device tries again).
fn refused(error: String) -> ApiError {
    match crate::bots_glue::dispatch_error_status(&error) {
        s @ StatusCode::SERVICE_UNAVAILABLE => (s, error),
        _ => (StatusCode::CONFLICT, error),
    }
}

/// The first answer to message `id`, when it was already taken (#16): the device lost that answer
/// and sends the message again. Its key depends on the state of the thread at the first call, so
/// each one is read. Without a saved decision the message started its own turn.
fn already_taken(
    rt: &FondationRuntime,
    thread_id: &str,
    id: &str,
    text: &str,
) -> Result<Option<FollowUpRecord>, ApiError> {
    if let Some(rec) = load_records(rt, thread_id)
        .into_iter()
        .find(|r| r.client_msg_id == id)
    {
        return Ok(Some(rec));
    }
    for key in [
        format!("followup_{id}"),
        format!("followup_q_{id}"),
        crate::turn_effects::queued_send_key(id),
    ] {
        if rt.store.get_receipt(&key).map_err(internal)?.is_some() {
            return Ok(Some(FollowUpRecord {
                client_msg_id: id.into(),
                routing: FollowUpRouting {
                    mode: RoutedMode::Queue,
                    decided_by: DecidedBy::Rule,
                    reason: "already received".into(),
                },
                text: text.into(),
                at_ms: now_ms(),
                also_queued: false,
                started_turn: !key.starts_with("followup_q_"),
                choices: Default::default(),
                undelivered: false,
                held: None,
            }));
        }
    }
    Ok(None)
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
    if let Some(rec) = already_taken(&rt, &thread_id, &id, &body.text)? {
        return Ok(Json(rec));
    }
    // "/goal pause" is for the goal of the chat, not for its agent.
    let files = body.attachments.len();
    if let Some(done) = crate::thread_goals::apply_text_command(&rt, &thread_id, &body.text, files)
    {
        done?;
        return Ok(Json(FollowUpRecord {
            client_msg_id: id,
            routing: FollowUpRouting {
                mode: RoutedMode::Queue,
                decided_by: DecidedBy::Rule,
                reason: "a command for the goal".into(),
            },
            text: body.text,
            at_ms: now_ms(),
            also_queued: false,
            started_turn: true,
            choices: body.choices,
            undelivered: false,
            held: None,
        }));
    }
    // A chat that waits to move stays here, a chat that moved takes no message.
    if let Some(refused) = crate::thread_handoff::message_refusal(&rt, &thread_id) {
        return Err(refused);
    }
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
        .map_err(refused)?;
        // A sub-agent whose task did not start yet keeps it behind the task (#12).
        let waits = rt
            .store
            .list_queued_turns(&thread_id)
            .map_err(internal)?
            .iter()
            .any(|q| q.run_id == id);
        return Ok(Json(FollowUpRecord {
            client_msg_id: id,
            routing: FollowUpRouting {
                mode: RoutedMode::Queue,
                decided_by: DecidedBy::Rule,
                reason: if waits {
                    REASON_NOT_READY
                } else {
                    "the thread was idle"
                }
                .into(),
            },
            text: body.text,
            at_ms: now_ms(),
            also_queued: false,
            started_turn: !waits,
            choices: body.choices,
            undelivered: false,
            held: None,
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
    let corrected = waiting_message(&rt, &thread_id);
    let input = FollowUpInput {
        requested: body.mode,
        setting,
        text: &body.text,
        has_attachments: !body.attachments.is_empty(),
        switches_provider,
        from_agent: false,
        can_steer: thread_can_steer(&rt, &thread_id),
        last_message_waits: corrected.is_some(),
        state: &state,
    };
    let mut routing = route(&input, None);
    let held = match &state {
        RunState::Starting { run_id, .. } if routing.mode == RoutedMode::Queue => {
            route_once_running(&input).map(|routing| HeldSteer {
                run_id: run_id.clone(),
                routing,
            })
        }
        _ => None,
    };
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
        .map_err(refused)?;
        if let Some(corrected) = &corrected
            && routing.reason == REASON_CORRECTS_WAITING
        {
            place_behind(&rt, &thread_id, &id, corrected);
        }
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
        undelivered: false,
        held,
    };
    let client_msg_id = rec.client_msg_id.clone();
    save_record(&rt, &thread_id, rec.clone())?;
    // The turn started, or the agent refused the message, before the record was there.
    if let Some(held) = &rec.held
        && matches!(thread_state(&rt, &thread_id)?, RunState::Running { run_id, .. } if run_id == held.run_id)
    {
        deliver_held(&rt, &thread_id, &held.run_id);
    }
    let copy = format!("str_{client_msg_id}{UNREAD_SUFFIX}");
    if rec.routing.mode == RoutedMode::Steer
        && let Ok(queue) = rt.store.list_queued_turns(&thread_id)
        && queue.iter().any(|q| q.run_id == copy)
    {
        mark_undelivered(&rt, &thread_id, &copy);
    }
    let saved = load_records(&rt, &thread_id)
        .into_iter()
        .find(|r| r.client_msg_id == client_msg_id);
    Ok(Json(saved.unwrap_or(rec)))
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

/// Sends the queued message of `rec` to the running turn and takes it out of the queue: the "Send
/// now" of the queue, offered while the run can read it. An edited message goes with its new text.
fn send_queued_as_steer(
    rt: &FondationRuntime,
    thread_id: &str,
    rec: &mut FollowUpRecord,
) -> Result<(), ApiError> {
    let id = &rec.client_msg_id;
    let q = rt
        .store
        .list_queued_turns(thread_id)
        .map_err(internal)?
        .into_iter()
        .find(|q| q.run_id == *id)
        .ok_or((
            StatusCode::CONFLICT,
            "This message already started its own turn.".into(),
        ))?;
    let state = thread_state(rt, thread_id)?;
    let command = send_now_command(thread_id, &q, &state, thread_can_steer(rt, thread_id))
        .filter(|c| matches!(c, OrchestrationCommand::SteerRun { .. }))
        .ok_or((
            StatusCode::CONFLICT,
            "The running turn can't read this message now.".into(),
        ))?;
    dispatch(rt, format!("queue_send_now_{id}"), command).map_err(|e| (StatusCode::CONFLICT, e))?;
    rt.store.take_queued_turn(thread_id, id).map_err(internal)?;
    rt.publish_queue_change(thread_id);
    // The label of a steer is found by its text.
    rec.text = q.text;
    Ok(())
}

/// The copy of a steer the agent did not read still waits, or it has run. Once the person took it out of the
/// queue, the message can be queued again.
fn unread_copy_is_used(rt: &FondationRuntime, thread_id: &str, id: &str) -> Result<bool, ApiError> {
    let copy = format!("str_{id}{UNREAD_SUFFIX}");
    let state = rt.store.load_orchestrator_state().map_err(internal)?;
    let ran = state
        .thread_runs
        .get(thread_id)
        .is_some_and(|runs| runs.contains(&copy));
    let queue = rt.store.list_queued_turns(thread_id).map_err(internal)?;
    Ok(ran || queue.iter().any(|q| q.run_id == copy))
}

async fn api_switch(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, client_msg_id)): AxumPath<(String, String)>,
) -> Result<Json<FollowUpRecord>, ApiError> {
    let mut rec = load_records(&rt, &thread_id)
        .into_iter()
        .find(|r| r.client_msg_id == client_msg_id)
        .ok_or((StatusCode::NOT_FOUND, "message not found".into()))?;
    match rec.routing.mode {
        RoutedMode::Queue => {
            send_queued_as_steer(&rt, &thread_id, &mut rec)?;
            rec.held = None;
            rec.routing = FollowUpRouting {
                mode: RoutedMode::Steer,
                decided_by: DecidedBy::User,
                reason: REASON_YOU_CHOSE.into(),
            };
        }
        RoutedMode::Steer => {
            // The agent has read it (Claude and Codex take a steer within a second): queue a copy.
            if rec.also_queued
                || rec.undelivered && unread_copy_is_used(&rt, &thread_id, &client_msg_id)?
            {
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
