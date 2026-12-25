//! The main chat (#28): one conversation that oversees every other chat of this daemon.
//! Contract: docs/specs/2026-12-23-main-chat.md.
//!
//! It is a coordinator chat (#12) with a fixed thread id, so there is never a second one. It
//! adds three things to that coordinator:
//! - a live view of every chat, computed from the orchestrator state (`view.rs`);
//! - entries it writes on its own when a chat needs the person, is blocked, failed or finished
//!   (`watch.rs`), made from the data, with no model call and no turn of its agent;
//! - other tools on the same `fondation-agents` server (`tools.rs`): the chats of every project
//!   instead of its own sub-agents, and none that answers a question or an approval.
//!
//! Questions and approvals of any chat are answered by the person through the routes that exist:
//! `GET /api/threads/thr_main_chat/child-requests` lists them.
//!
//! Routes:
//! - `GET /api/main-chat`: is it on, its name and its thread.
//! - `POST /api/main-chat/open`: creates it the first time, turns it on. Any number of devices
//!   may ask at once.
//! - `POST /api/main-chat/close`: turns it off; only then can its thread be deleted.
//! - `GET /api/main-chat/overview`: the live view, with an `ETag`.

pub(crate) mod person;
pub(crate) mod tools;
pub(crate) mod view;
mod watch;

#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use axum::extract::{Query, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_ext_api::{CommandGuard, GuardDecision, Hooks};
use fondation_orchestrator::OrchestratorState;
use fondation_protocol::main_chat::{MAIN_CHAT_ID, MAIN_CHAT_NAME, MAIN_CHAT_ORIGIN};
use fondation_protocol::{
    CommandEnvelope, DomainEvent, InteractionMode, OrchestrationCommand, ThreadMode, TurnItem,
};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use tokio::sync::Notify;

use crate::{FondationRuntime, coordinator, managed_policy, no_project, now_ms};
use view::{Ended, Filter};

pub(crate) use watch::spawn;

/// KV entry with everything the main chat remembers.
const KEY: &str = "main_chat.state";
/// Chats the apps get at most in one view.
const OVERVIEW_LIMIT: usize = 200;

/// What survives a restart.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
struct Doc {
    /// Off until the person opens it for the first time.
    enabled: bool,
    /// Per chat, the last ended turn dealt with (written, or seen by the person).
    ended: BTreeMap<String, Ended>,
    /// Requests and paused runs dealt with: key to the time of their entry.
    seen: BTreeMap<String, i64>,
    /// Rows with an entry still open: they are written again once it is over.
    open_rows: Vec<TurnItem>,
    /// A row decided but maybe not in the timeline yet. Its id is its idempotency key, so a
    /// restart between the two writes neither loses it nor writes it twice.
    pending: Option<TurnItem>,
    /// Entries the agent has not read yet, one line each.
    unread: Vec<String>,
    /// Revision of the view its agent read last.
    context_rev: Option<String>,
}

/// The main chat's state, one per runtime (`rt.slots`).
pub(crate) struct MainChat {
    doc: Mutex<Doc>,
    /// Copy of `doc.enabled`, read by the guard under the dispatch lock.
    enabled: AtomicBool,
    /// A request is kept back because the person has that chat open.
    held: AtomicBool,
    wake: Notify,
    creating: tokio::sync::Mutex<()>,
    /// Comparisons made, for the test of the cost at rest.
    #[cfg(test)]
    looks: std::sync::atomic::AtomicUsize,
}

impl MainChat {
    fn load(store: &FondationStore) -> Self {
        let doc: Doc = store
            .get_kv(KEY)
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        Self {
            enabled: AtomicBool::new(doc.enabled),
            doc: Mutex::new(doc),
            held: AtomicBool::new(false),
            wake: Notify::new(),
            creating: tokio::sync::Mutex::new(()),
            #[cfg(test)]
            looks: Default::default(),
        }
    }

    pub(crate) fn is_on(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    /// Replaces the state, in the store first.
    fn save(&self, store: &FondationStore, doc: &mut Doc, next: Doc) -> Result<(), String> {
        if *doc != next {
            let v = serde_json::to_value(&next).map_err(|e| e.to_string())?;
            store.put_kv(KEY, &v, now_ms()).map_err(|e| e.to_string())?;
            self.enabled.store(next.enabled, Ordering::Relaxed);
            *doc = next;
        }
        Ok(())
    }
}

/// Registers the service and the guards, from `FondationRuntime::new`.
pub(crate) fn install(rt: &FondationRuntime, hooks: &mut Hooks) {
    let service = Arc::new(MainChat::load(&rt.store));
    hooks.add_guard(Arc::new(Protection(Arc::clone(&service))));
    hooks.add_guard(Arc::new(Reserved));
    let _ = rt.slots.set(service);
}

pub(crate) fn service(rt: &FondationRuntime) -> Option<Arc<MainChat>> {
    rt.slots.get::<MainChat>()
}

/// `thread_id` is the main chat, and it is on.
pub(crate) fn is_active(rt: &FondationRuntime, thread_id: &str) -> bool {
    thread_id == MAIN_CHAT_ID && service(rt).is_some_and(|s| s.is_on())
}

const KEEP: &str = "The main chat is always there. Turn it off first.";

/// While it is on, nothing removes, hides, moves or downgrades the main chat.
struct Protection(Arc<MainChat>);

impl CommandGuard for Protection {
    fn guard(&self, state: &OrchestratorState, cmd: &OrchestrationCommand) -> GuardDecision {
        if !self.0.is_on() {
            return GuardDecision::Allow;
        }
        use OrchestrationCommand as C;
        let refused = match cmd {
            C::DeleteThread { thread_id }
            | C::ArchiveThread {
                thread_id,
                archived: true,
            }
            | C::SettleThread {
                thread_id,
                settled: true,
            }
            | C::SnoozeThread {
                thread_id,
                snoozed_until_ms: Some(_),
            }
            | C::AutoSettleThread { thread_id, .. }
            | C::SetThreadMode {
                thread_id,
                mode: ThreadMode::Normal,
            } => thread_id == MAIN_CHAT_ID,
            C::UpdateThread {
                thread_id,
                project_id: Some(to),
                ..
            } => {
                thread_id == MAIN_CHAT_ID
                    && state
                        .threads
                        .get(MAIN_CHAT_ID)
                        .is_some_and(|t| t.project_id != *to)
            }
            C::DeleteProject { project_id } => state
                .threads
                .get(MAIN_CHAT_ID)
                .is_some_and(|t| t.project_id == *project_id),
            _ => false,
        };
        if refused {
            GuardDecision::Deny(KEEP.into())
        } else {
            GuardDecision::Allow
        }
    }
}

/// Only [`open`] creates the main chat: another writer would replace its row.
struct Reserved;

impl CommandGuard for Reserved {
    fn guard(&self, _: &OrchestratorState, cmd: &OrchestrationCommand) -> GuardDecision {
        let taken = match cmd {
            OrchestrationCommand::CreateThread {
                thread_id,
                link_origin,
                ..
            } => thread_id == MAIN_CHAT_ID || link_origin.as_deref() == Some(MAIN_CHAT_ORIGIN),
            OrchestrationCommand::ForkThread { new_thread_id, .. } => new_thread_id == MAIN_CHAT_ID,
            OrchestrationCommand::DelegateSubagent {
                child_thread_id, ..
            } => child_thread_id == MAIN_CHAT_ID,
            _ => false,
        };
        if taken {
            GuardDecision::Deny("This chat id is reserved for the main chat.".into())
        } else {
            GuardDecision::Allow
        }
    }

    fn applies_to_internal(&self) -> bool {
        false
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct Status {
    pub enabled: bool,
    pub name: String,
    /// `None` until it was opened once.
    pub thread_id: Option<String>,
}

fn status(rt: &FondationRuntime) -> Status {
    let thread = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|s| s.threads.get(MAIN_CHAT_ID).map(|t| t.title.clone()));
    Status {
        enabled: service(rt).is_some_and(|s| s.is_on()) && thread.is_some(),
        name: thread.clone().unwrap_or_else(|| MAIN_CHAT_NAME.into()),
        thread_id: thread.map(|_| MAIN_CHAT_ID.into()),
    }
}

#[derive(Debug, Default, Deserialize)]
pub(crate) struct OpenBody {
    /// Agent of the main chat the first time. Default: the default provider of the settings.
    #[serde(default)]
    provider_instance_id: Option<String>,
    #[serde(default)]
    model_id: Option<String>,
}

fn dispatch(rt: &FondationRuntime, command: OrchestrationCommand) -> Result<(), String> {
    rt.dispatch_internal(CommandEnvelope {
        idempotency_key: format!("main_chat_{}", uuid::Uuid::now_v7().simple()),
        command,
    })
    .map(|_| ())
}

/// Creates the main chat when there is none, and turns it on. Calls are served one at a time.
pub(crate) async fn open(
    rt: &Arc<FondationRuntime>,
    root: &Path,
    body: OpenBody,
) -> Result<Status, String> {
    let service = service(rt).ok_or("the main chat is not available")?;
    let _one = service.creating.lock().await;
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    let mode = OrchestrationCommand::SetThreadMode {
        thread_id: MAIN_CHAT_ID.into(),
        mode: ThreadMode::Coordinator,
    };
    if !state.threads.contains_key(MAIN_CHAT_ID) {
        create(rt, root, body)?;
        // An agent that takes no Fondation tool cannot oversee anything: said now, not later.
        coordinator::ask_agent(rt, &mode).await;
        if let Err(e) = dispatch(rt, mode) {
            let _ = dispatch(
                rt,
                OrchestrationCommand::DeleteThread {
                    thread_id: MAIN_CHAT_ID.into(),
                },
            );
            return Err(e);
        }
        tracing::info!("main_chat_created");
    } else if state.threads[MAIN_CHAT_ID].mode.is_normal() {
        dispatch(rt, mode)?;
    }
    if state
        .threads
        .get(MAIN_CHAT_ID)
        .is_some_and(|t| t.archived_at_ms.is_some())
    {
        dispatch(
            rt,
            OrchestrationCommand::ArchiveThread {
                thread_id: MAIN_CHAT_ID.into(),
                archived: false,
            },
        )?;
    }
    if !service.is_on() {
        watch::turn_on(rt, &service)?;
    }
    tell_devices(rt);
    Ok(status(rt))
}

/// The thread itself: outside any project, pinned, and never settled by inactivity.
fn create(rt: &Arc<FondationRuntime>, root: &Path, body: OpenBody) -> Result<(), String> {
    let project = no_project::ensure_no_project(rt.core(), root)?;
    let settings = rt.store.get_settings().unwrap_or_default();
    dispatch(
        rt,
        OrchestrationCommand::CreateThread {
            thread_id: MAIN_CHAT_ID.into(),
            project_id: project.project_id,
            title: MAIN_CHAT_NAME.into(),
            provider_instance_id: body
                .provider_instance_id
                .filter(|p| !p.trim().is_empty())
                .unwrap_or(settings.default_provider_instance_id),
            model_id: body.model_id.filter(|m| !m.trim().is_empty()),
            runtime_mode: managed_policy::clamp_runtime_mode(settings.default_runtime_mode),
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: Some(String::new()),
            parent_thread_id: None,
            link_origin: Some(MAIN_CHAT_ORIGIN.into()),
            is_side_chat: false,
        },
    )?;
    dispatch(
        rt,
        OrchestrationCommand::UpdateThread {
            thread_id: MAIN_CHAT_ID.into(),
            title: None,
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: Some(true),
            group_name: None,
            project_id: None,
        },
    )?;
    dispatch(
        rt,
        OrchestrationCommand::SetThreadAutoSettle {
            thread_id: MAIN_CHAT_ID.into(),
            disabled: true,
        },
    )
}

/// Turns the main chat off: no entry, no tool. Its thread stays until the person deletes it.
fn close(rt: &FondationRuntime) -> Result<Status, String> {
    if let Some(s) = service(rt) {
        let mut doc = s.doc.lock();
        let next = Doc {
            enabled: false,
            ..doc.clone()
        };
        s.save(&rt.store, &mut doc, next)?;
    }
    tell_devices(rt);
    Ok(status(rt))
}

/// The other devices read the status again: turned on or off on one, it is on all.
fn tell_devices(rt: &FondationRuntime) {
    let _ = rt.events_tx.send((0, DomainEvent::MainChatChanged));
}

/// The view of every chat, now.
pub(crate) fn overview(
    rt: &FondationRuntime,
    filter: &Filter<'_>,
) -> Result<view::Overview, String> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    let ended = service(rt)
        .map(|s| s.doc.lock().ended.clone())
        .unwrap_or_default();
    Ok(view::overview(&state, &ended, now_ms(), filter))
}

/// A device changed what it shows: a question kept back for it may be due.
pub(crate) fn presence_changed(rt: &FondationRuntime) {
    if let Some(s) = service(rt)
        && s.held.load(Ordering::Relaxed)
    {
        s.wake.notify_one();
    }
}

type ApiError = (StatusCode, String);

fn internal(e: String) -> ApiError {
    (StatusCode::INTERNAL_SERVER_ERROR, e)
}

async fn api_status(State(rt): State<Arc<FondationRuntime>>) -> Json<Status> {
    Json(status(&rt))
}

async fn api_open(
    State(rt): State<Arc<FondationRuntime>>,
    body: Option<Json<OpenBody>>,
) -> Result<Json<Status>, ApiError> {
    let body = body.map(|b| b.0).unwrap_or_default();
    open(&rt, &no_project::default_root(), body)
        .await
        .map(Json)
        .map_err(|e| (StatusCode::CONFLICT, e))
}

async fn api_close(State(rt): State<Arc<FondationRuntime>>) -> Result<Json<Status>, ApiError> {
    close(&rt).map(Json).map_err(internal)
}

#[derive(Debug, Default, Deserialize)]
struct OverviewQuery {
    #[serde(default)]
    state: Option<String>,
    #[serde(default)]
    project_id: Option<String>,
}

async fn api_overview(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<OverviewQuery>,
    headers: HeaderMap,
) -> Result<Response, ApiError> {
    let v = overview(
        &rt,
        &Filter {
            state: q.state.as_deref(),
            project_id: q.project_id.as_deref(),
            limit: OVERVIEW_LIMIT,
        },
    )
    .map_err(internal)?;
    let etag = format!("\"{}\"", v.rev);
    let same = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|h| h.to_str().ok())
        .is_some_and(|h| h == etag);
    Ok(if same {
        (StatusCode::NOT_MODIFIED, [(header::ETAG, etag)]).into_response()
    } else {
        ([(header::ETAG, etag)], Json(v)).into_response()
    })
}

pub(crate) fn router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/main-chat", get(api_status))
        .route("/api/main-chat/open", post(api_open))
        .route("/api/main-chat/close", post(api_close))
        .route("/api/main-chat/overview", get(api_overview))
}
