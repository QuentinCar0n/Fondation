//! [threads-B] Moving a thread to a linked machine (`threadHandoffEnvironment`: options, start,
//! cancel, adopt; ThreadHandoffSheet, ThreadHandoffCard, ThreadMovedDivider).
//!
//! - `GET  /api/threads/{id}/handoff/options` : linked machines the thread can move to. Each one is
//!   asked for its projects; an unreachable machine carries a `reason`. A machine without a project
//!   of the same name asks the user to pick one (`project_selection_required`, `project_choices`).
//! - `POST /api/threads/{id}/handoff` `{ environment_id, project_id? }` : starts the move. While a
//!   turn runs the move waits (`pending`, "Moving to X when this turn ends"); otherwise it departs at
//!   once: the conversation is sent to the other machine (`POST /api/handoff/receive` there), and
//!   this copy becomes read-only (`departed`), or the move fails (`failed`, with the reason).
//! - `POST /api/threads/{id}/handoff/cancel` `{ handoff_id? }` : "Keep it here" (pending) or
//!   "Dismiss" (failed).
//! - `POST /api/threads/{id}/handoff/adopt` : "Make it a normal thread" for a thread that arrived
//!   over a link below full access.
//! - `GET  /api/threads/{id}/handoff` : `{ handoff, arrival, awaits_adoption }`. A pending move
//!   departs here once the thread's turn has ended.
//! - `POST /api/handoff/receive`, `GET /api/handoff/projects` : the receiving machine's side.
//!
//! A message sent while the move is pending keeps the thread here; a departed thread refuses
//! new messages (409).

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_protocol::{
    CommandEnvelope, DomainEvent, OrchestrationCommand, RunState, TurnItem, TurnItemKind,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::FondationRuntime;

type ApiErr = (StatusCode, String);

pub fn thread_handoff_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route(
            "/api/threads/{thread_id}/handoff",
            get(api_state).post(api_start),
        )
        .route("/api/threads/{thread_id}/handoff/options", get(api_options))
        .route("/api/threads/{thread_id}/handoff/cancel", post(api_cancel))
        .route("/api/threads/{thread_id}/handoff/adopt", post(api_adopt))
        .route("/api/handoff/receive", post(api_receive))
        .route("/api/handoff/projects", get(api_projects))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Handoff {
    pub handoff_id: String,
    /// pending | departing | departed | failed
    pub state: String,
    pub environment_id: String,
    pub label: String,
    /// The thread it continues as on the other machine (departed).
    pub thread_id: Option<String>,
    pub project_id: Option<String>,
    #[serde(default)]
    pub add_project: bool,
    pub last_error: Option<String>,
    /// Last ordinal of the thread when the move was asked for: a later user message keeps it here.
    pub after_ordinal: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Arrival {
    pub from_environment_id: String,
    pub from_label: String,
    /// The divider sits after this ordinal (the imported messages).
    pub after_ordinal: u64,
    /// Moved over a link below full access, not yet made a normal thread.
    pub limited: bool,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn key(thread_id: &str) -> String {
    format!("thread_handoff:{thread_id}")
}
fn arrival_key(thread_id: &str) -> String {
    format!("thread_arrival:{thread_id}")
}

pub fn load(rt: &FondationRuntime, thread_id: &str) -> Option<Handoff> {
    rt.store
        .get_kv(&key(thread_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
}
fn save(rt: &FondationRuntime, thread_id: &str, h: Option<&Handoff>) {
    match h {
        Some(h) => {
            let _ = rt.store.put_kv(&key(thread_id), &json!(h), now_ms());
        }
        None => {
            let _ = rt.store.delete_kv(&key(thread_id));
        }
    }
}
pub fn load_arrival(rt: &FondationRuntime, thread_id: &str) -> Option<Arrival> {
    rt.store
        .get_kv(&arrival_key(thread_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
}

fn thread_items(rt: &FondationRuntime, thread_id: &str) -> Result<Vec<TurnItem>, ApiErr> {
    let mut all: Vec<TurnItem> = vec![];
    let mut before: Option<u64> = None;
    loop {
        let page = rt
            .store
            .get_thread_page(thread_id, before, 200)
            .map_err(|_| {
                (
                    StatusCode::NOT_FOUND,
                    format!("Thread not found: {thread_id}"),
                )
            })?;
        let first = page.items.first().map(|i| i.ordinal);
        let mut items = page.items;
        items.append(&mut all);
        all = items;
        match (page.has_earlier, first) {
            (true, Some(f)) if f > 1 => before = Some(f),
            _ => return Ok(all),
        }
    }
}

fn last_ordinal(rt: &FondationRuntime, thread_id: &str) -> u64 {
    rt.store
        .get_thread_page(thread_id, None, 1)
        .ok()
        .and_then(|p| p.items.last().map(|i| i.ordinal))
        .unwrap_or(0)
}

fn turn_running(rt: &FondationRuntime, thread_id: &str) -> Option<bool> {
    let page = rt.store.get_thread_page(thread_id, None, 1).ok()?;
    Some(matches!(
        page.thread.run_state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::AwaitingInput { .. }
            | RunState::Compacting { .. }
            | RunState::AwaitingCheckpoint { .. }
    ))
}

/// A bot's home thread stays on this machine: the bot runs it here, in its own folder.
fn is_bot_home(rt: &FondationRuntime, thread_id: &str) -> bool {
    rt.store.load_orchestrator_state().is_ok_and(|s| {
        s.threads
            .get(thread_id)
            .is_some_and(fondation_bots::guard::is_bot_home_thread)
    })
}

fn peer(rt: &FondationRuntime, env_id: &str) -> Option<fondation_protocol::PeerLink> {
    rt.store
        .list_peer_links()
        .ok()?
        .into_iter()
        .find(|p| p.environment_id == env_id)
}

/// A client for the linked machine `env_id`, with the token this daemon holds for it.
fn client(rt: &FondationRuntime, env_id: &str) -> Option<reqwest::Client> {
    crate::peer_tokens::client(rt, env_id, std::time::Duration::from_secs(8))
}

/// Short health probe of a linked machine (1.5 s), for the departed card.
async fn target_answers(rt: &FondationRuntime, env_id: &str) -> bool {
    let Some(p) = peer(rt, env_id) else {
        return false;
    };
    let Ok(c) = reqwest::Client::builder()
        .timeout(std::time::Duration::from_millis(1500))
        .build()
    else {
        return false;
    };
    matches!(c.get(format!("{}/api/health", base(&p.endpoint))).send().await, Ok(r) if r.status().is_success())
}

fn base(endpoint: &str) -> String {
    endpoint.trim_end_matches('/').to_string()
}

// ── Options ──

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProjectChoice {
    pub id: String,
    pub name: String,
    pub root_path: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct HandoffOption {
    pub environment_id: String,
    pub label: String,
    pub reason: Option<String>,
    pub project_selection_required: bool,
    pub project_choices: Vec<ProjectChoice>,
}

/// `projectSelectionRequired`: the other machine has no project of the same name, so the user
/// picks one there (or adds it).
pub fn option_for(
    env_id: &str,
    label: &str,
    project_name: &str,
    projects: Option<Vec<ProjectChoice>>,
) -> HandoffOption {
    match projects {
        None => HandoffOption {
            environment_id: env_id.into(),
            label: label.into(),
            reason: Some(format!("{label} is not reachable right now.")),
            project_selection_required: false,
            project_choices: vec![],
        },
        Some(list) => {
            let same = list.iter().any(|p| p.name == project_name);
            HandoffOption {
                environment_id: env_id.into(),
                label: label.into(),
                reason: None,
                project_selection_required: !same,
                project_choices: if same { vec![] } else { list },
            }
        }
    }
}

async fn api_options(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Value>, ApiErr> {
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let thread = st.threads.get(&thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("Thread not found: {thread_id}"),
    ))?;
    let project_name = st
        .projects
        .get(&thread.project_id)
        .map(|p| p.name.clone())
        .unwrap_or_default();
    let peers = rt.store.list_peer_links().unwrap_or_default();
    let mut options = vec![];
    for p in peers {
        let projects = match client(&rt, &p.environment_id) {
            Some(c) => match c
                .get(format!("{}/api/handoff/projects", base(&p.endpoint)))
                .send()
                .await
            {
                Ok(r) if r.status().is_success() => r.json::<Vec<ProjectChoice>>().await.ok(),
                _ => None,
            },
            None => None,
        };
        options.push(option_for(
            &p.environment_id,
            &p.name,
            &project_name,
            projects,
        ));
    }
    Ok(Json(json!({ "options": options })))
}

async fn api_projects(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<ProjectChoice>>, ApiErr> {
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let mut list: Vec<ProjectChoice> = st
        .projects
        .values()
        .map(|p| ProjectChoice {
            id: p.id.clone(),
            name: p.name.clone(),
            root_path: p.root_path.clone(),
        })
        .collect();
    list.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(Json(list))
}

// ── Start, progress ──

#[derive(Debug, Deserialize)]
pub struct StartBody {
    pub environment_id: String,
    #[serde(default)]
    pub project_id: Option<String>,
    /// "Add project and move": the other machine clones this project's repository first.
    #[serde(default)]
    pub add_project: bool,
}

pub(crate) async fn api_start(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<StartBody>,
) -> Result<Json<Value>, ApiErr> {
    let running = turn_running(&rt, &thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("Thread not found: {thread_id}"),
    ))?;
    if is_bot_home(&rt, &thread_id) {
        return Err((
            StatusCode::CONFLICT,
            fondation_orchestrator::OrchestratorError::BotHomeThreadMove.to_string(),
        ));
    }
    if let Some(h) = load(&rt, &thread_id)
        && h.state != "failed"
    {
        return Err((
            StatusCode::CONFLICT,
            format!("This thread is already moving to {}.", h.label),
        ));
    }
    let p = peer(&rt, &body.environment_id).ok_or((
        StatusCode::NOT_FOUND,
        "That machine is not linked to this one.".to_string(),
    ))?;
    let h = Handoff {
        handoff_id: format!("ho_{}", uuid::Uuid::new_v4().simple()),
        state: if running {
            "pending".into()
        } else {
            "departing".into()
        },
        environment_id: p.environment_id.clone(),
        label: p.name.clone(),
        thread_id: None,
        project_id: body.project_id.clone(),
        add_project: body.add_project,
        last_error: None,
        after_ordinal: last_ordinal(&rt, &thread_id),
    };
    save(&rt, &thread_id, Some(&h));
    if !running {
        depart(Arc::clone(&rt), thread_id.clone(), h.clone()).await;
    }
    Ok(Json(json!({ "handoff": load(&rt, &thread_id) })))
}

/// Sends the conversation to the other machine and records how it went.
async fn depart(rt: Arc<FondationRuntime>, thread_id: String, mut h: Handoff) {
    h.state = "departing".into();
    save(&rt, &thread_id, Some(&h));
    let outcome = send_to_peer(&rt, &thread_id, &h).await;
    // A cancel meanwhile wins.
    if load(&rt, &thread_id).map(|c| c.handoff_id) != Some(h.handoff_id.clone()) {
        return;
    }
    match outcome {
        Ok(new_id) => {
            h.state = "departed".into();
            h.thread_id = Some(new_id);
        }
        Err(e) => {
            h.state = "failed".into();
            h.last_error = Some(e);
        }
    }
    save(&rt, &thread_id, Some(&h));
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ImportedMessage {
    /// user | assistant
    pub role: String,
    pub text: String,
}

pub fn exported_messages(items: &[TurnItem]) -> Vec<ImportedMessage> {
    items
        .iter()
        .filter_map(|i| match &i.kind {
            TurnItemKind::UserMessage { text, .. } => Some(ImportedMessage {
                role: "user".into(),
                text: text.clone(),
            }),
            TurnItemKind::AssistantMessage { text, .. } if !text.trim().is_empty() => {
                Some(ImportedMessage {
                    role: "assistant".into(),
                    text: text.clone(),
                })
            }
            _ => None,
        })
        .collect()
}

async fn send_to_peer(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    h: &Handoff,
) -> Result<String, String> {
    let p = peer(rt, &h.environment_id)
        .ok_or_else(|| format!("{} is no longer linked to this machine.", h.label))?;
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    let thread = st
        .threads
        .get(thread_id)
        .ok_or_else(|| "The thread no longer exists.".to_string())?;
    let project_name = st
        .projects
        .get(&thread.project_id)
        .map(|p| p.name.clone())
        .unwrap_or_default();
    let items = thread_items(rt, thread_id).map_err(|e| e.1)?;
    let me = rt.descriptor();
    let limited = !matches!(p.access.as_deref(), None | Some("full-access"));
    let clone_remote_url = if h.add_project {
        let root = st
            .projects
            .get(&thread.project_id)
            .map(|p| p.root_path.clone())
            .unwrap_or_default();
        let url = fondation_git::git_command(std::path::Path::new(&root))
            .args(["remote", "get-url", "origin"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|u| !u.is_empty());
        Some(url.ok_or_else(|| "This project has no remote repository to clone.".to_string())?)
    } else {
        None
    };
    let body = json!({
        "source_environment_id": me.environment_id,
        "source_label": me.name,
        "title": thread.title,
        "project_id": h.project_id,
        "project_name": project_name,
        "provider_instance_id": thread.provider_instance_id,
        "model_id": thread.model_id,
        "messages": exported_messages(&items),
        "limited": limited,
        "clone_remote_url": clone_remote_url,
    });
    let c =
        client(rt, &p.environment_id).ok_or_else(|| "Could not move the thread.".to_string())?;
    let resp = c
        .post(format!("{}/api/handoff/receive", base(&p.endpoint)))
        .json(&body)
        .send()
        .await
        .map_err(|_| {
            format!(
                "{} did not answer. Check that it is on and try again.",
                h.label
            )
        })?;
    let status = resp.status();
    let v: Value = resp.json().await.unwrap_or(Value::Null);
    if !status.is_success() {
        return Err(v
            .get("message")
            .and_then(Value::as_str)
            .map(String::from)
            .unwrap_or_else(|| format!("{} refused the move.", h.label)));
    }
    v.get("thread_id")
        .and_then(Value::as_str)
        .map(String::from)
        .ok_or_else(|| format!("{} refused the move.", h.label))
}

async fn api_state(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Value>, ApiErr> {
    let running = turn_running(&rt, &thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("Thread not found: {thread_id}"),
    ))?;
    let mut h = load(&rt, &thread_id);
    if let Some(cur) = h.clone()
        && cur.state == "pending"
        && !running
    {
        depart(Arc::clone(&rt), thread_id.clone(), cur).await;
        h = load(&rt, &thread_id);
    }
    let arrival = load_arrival(&rt, &thread_id);
    let awaits = arrival.as_ref().is_some_and(|a| a.limited);
    // "Connecting to <machine>…": the thread left, but its machine does not answer right now.
    let target_connecting = match h.as_ref().filter(|x| x.state == "departed") {
        Some(x) => !target_answers(&rt, &x.environment_id).await,
        None => false,
    };
    Ok(Json(
        json!({ "handoff": h, "arrival": arrival, "awaits_adoption": awaits, "target_connecting": target_connecting }),
    ))
}

#[derive(Debug, Deserialize, Default)]
pub struct CancelBody {
    #[serde(default)]
    pub handoff_id: Option<String>,
}

async fn api_cancel(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    body: Option<Json<CancelBody>>,
) -> Result<Json<Value>, ApiErr> {
    let body = body.map(|b| b.0).unwrap_or_default();
    let h = load(&rt, &thread_id).ok_or((
        StatusCode::CONFLICT,
        "There is no move to cancel.".to_string(),
    ))?;
    if let Some(id) = &body.handoff_id
        && id != &h.handoff_id
    {
        return Err((
            StatusCode::CONFLICT,
            "That move is already over.".to_string(),
        ));
    }
    match h.state.as_str() {
        "pending" | "failed" => {
            save(&rt, &thread_id, None);
            Ok(Json(json!({ "ok": true })))
        }
        _ => Err((
            StatusCode::CONFLICT,
            format!("The thread is already moving to {}.", h.label),
        )),
    }
}

async fn api_adopt(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Value>, ApiErr> {
    let mut a = load_arrival(&rt, &thread_id).filter(|a| a.limited).ok_or((
        StatusCode::CONFLICT,
        "This thread is already a normal thread.".to_string(),
    ))?;
    if std::env::var("FONDATION_TEST_ADOPT_FAIL").is_ok_and(|v| v == "1") {
        return Err((
            StatusCode::FORBIDDEN,
            "Only someone who may run agents on this machine can take this thread over.".into(),
        ));
    }
    a.limited = false;
    let _ = rt
        .store
        .put_kv(&arrival_key(&thread_id), &json!(a), now_ms());
    Ok(Json(json!({ "ok": true })))
}

// ── Receiving side ──

#[derive(Debug, Deserialize)]
pub struct ReceiveBody {
    pub source_environment_id: String,
    pub source_label: String,
    pub title: String,
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default)]
    pub project_name: String,
    #[serde(default)]
    pub provider_instance_id: Option<String>,
    #[serde(default)]
    pub model_id: Option<String>,
    pub messages: Vec<ImportedMessage>,
    #[serde(default)]
    pub limited: bool,
    #[serde(default)]
    pub clone_remote_url: Option<String>,
}

fn refuse(msg: &str) -> (StatusCode, Json<Value>) {
    (StatusCode::CONFLICT, Json(json!({ "message": msg })))
}

/// One folder name under `~/Fondation`, from the URL or else the project's name: never a path that
/// leaves that folder (`..`, a `\\` or a drive on Windows).
pub(crate) fn clone_folder_name(url: &str, name: &str) -> Result<String, String> {
    use fondation_git::sources::{repo_name_from_url, validate_folder_name};
    match repo_name_from_url(url) {
        Some(n) => Ok(n),
        None => validate_folder_name(name)
            .map(String::from)
            .map_err(|_| format!("Cannot name a folder for {name}.")),
    }
}

/// Where the clone of `url` goes in `parent`: `name`, or `name-2`, `name-3`... when another folder
/// has it already. The first one that is free, or that is a clone of `url` (true): never a folder
/// that only has the same name (`git@host:notes.git` and `~/Fondation/notes`).
fn clone_place(parent: &std::path::Path, name: &str, url: &str) -> (std::path::PathBuf, bool) {
    let address = |s: &str| s.trim().trim_end_matches('/').to_string();
    let mut n = 1;
    loop {
        let dest = match n {
            1 => parent.join(name),
            _ => parent.join(format!("{name}-{n}")),
        };
        if dest.symlink_metadata().is_err() {
            return (dest, false);
        }
        // With a `.git` of its own: git would answer for a repository above it.
        let origin = dest.join(".git").exists().then(|| {
            fondation_git::git_command(&dest)
                .args(["config", "--get", "remote.origin.url"])
                .output()
        });
        if let Some(Ok(out)) = origin
            && address(&String::from_utf8_lossy(&out.stdout)) == address(url)
        {
            return (dest, true);
        }
        n += 1;
    }
}

/// "Add project and move": clones the repository under `~/Fondation/<name>` and adds the project.
fn clone_project(rt: &Arc<FondationRuntime>, url: &str, name: &str) -> Result<(), String> {
    let home = std::env::var("HOME")
        .map(std::path::PathBuf::from)
        .map_err(|_| "No home folder.".to_string())?;
    let dir_name = clone_folder_name(url, name)?;
    let (dest, cloned) = clone_place(&home.join("Fondation"), &dir_name, url);
    if !cloned {
        std::fs::create_dir_all(dest.parent().unwrap_or(&home)).map_err(|e| e.to_string())?;
        let out = fondation_git::git_command(std::path::Path::new("."))
            .args(["clone", "--quiet", "--", url])
            .arg(&dest)
            .output()
            .map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(format!(
                "Could not clone {name}: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
    }
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("handoff_project_{}", uuid::Uuid::new_v4().simple()),
        command: OrchestrationCommand::CreateProject {
            project_id: format!("prj_{}", uuid::Uuid::new_v4().simple()),
            name: name.to_string(),
            root_path: dest.to_string_lossy().into_owned(),
        },
    })
    .map(|_| ())
}

pub fn receive(rt: &Arc<FondationRuntime>, body: ReceiveBody) -> Result<String, String> {
    if body.project_id.is_none()
        && let Some(url) = &body.clone_remote_url
    {
        let st = rt
            .store
            .load_orchestrator_state()
            .map_err(|e| e.to_string())?;
        if !st.projects.values().any(|p| p.name == body.project_name) {
            clone_project(rt, url, &body.project_name)?;
        }
    }
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    let project = match &body.project_id {
        Some(id) => st.projects.get(id),
        None => st.projects.values().find(|p| p.name == body.project_name),
    }
    .ok_or_else(|| "Choose a project on this machine for the thread.".to_string())?;
    let provider = body
        .provider_instance_id
        .clone()
        .filter(|p| rt.providers.get(p).is_some())
        .unwrap_or_else(|| project.default_provider_instance_id.clone());
    let thread_id = format!("thr_{}", uuid::Uuid::new_v4().simple());
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("handoff_create_{thread_id}"),
        command: OrchestrationCommand::CreateThread {
            thread_id: thread_id.clone(),
            project_id: project.id.clone(),
            title: body.title.clone(),
            provider_instance_id: provider,
            model_id: body.model_id.clone(),
            runtime_mode: project.default_runtime_mode,
            interaction_mode: Default::default(),
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    })?;
    let now = now_ms();
    // C14: ordinals are chosen under the dispatch lock, from the state read there, so an item
    // another writer adds meanwhile cannot take the same ones.
    let mut n = 0;
    rt.commit_projection(
        &format!("handoff_import_{thread_id}"),
        &thread_id,
        |state| {
            // The thread's own first items (if any) keep their ordinals; imported messages
            // follow them.
            let base = state
                .next_ordinal
                .get(&thread_id)
                .copied()
                .unwrap_or(1)
                .max(last_ordinal(rt, &thread_id) + 1);
            let items: Vec<TurnItem> = body
                .messages
                .iter()
                .enumerate()
                .map(|(i, m)| TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: thread_id.clone(),
                    run_id: "run_handoff".into(),
                    ordinal: base + i as u64,
                    created_at_ms: now,
                    updated_at_ms: now,
                    kind: if m.role == "user" {
                        TurnItemKind::UserMessage {
                            text: m.text.clone(),
                            attachments: vec![],
                            is_steer: false,
                            sender: None,
                        }
                    } else {
                        TurnItemKind::AssistantMessage {
                            text: m.text.clone(),
                            streaming: false,
                        }
                    },
                })
                .collect();
            n = items.last().map(|i| i.ordinal).unwrap_or(0);
            Ok::<_, String>(
                items
                    .into_iter()
                    .map(DomainEvent::TurnItemUpserted)
                    .collect(),
            )
        },
        |e| e,
    )?;
    let arrival = Arrival {
        from_environment_id: body.source_environment_id.clone(),
        from_label: body.source_label.clone(),
        after_ordinal: n,
        limited: body.limited,
    };
    let _ = rt
        .store
        .put_kv(&arrival_key(&thread_id), &json!(arrival), now);
    Ok(thread_id)
}

async fn api_receive(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<ReceiveBody>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    receive(&rt, body)
        .map(|id| Json(json!({ "thread_id": id })))
        .map_err(|e| refuse(&e))
}

// ── Dispatch hook ──

/// A message sent while the move waits keeps the thread here ("Sending a message keeps it here
/// instead."); a moved thread refuses new messages.
pub fn send_refusal(rt: &FondationRuntime, cmd: &OrchestrationCommand) -> Option<ApiErr> {
    let OrchestrationCommand::SendTurn { thread_id, .. } = cmd else {
        return None;
    };
    let h = load(rt, thread_id)?;
    match h.state.as_str() {
        "pending" => {
            save(rt, thread_id, None);
            None
        }
        "departing" | "departed" => Some((
            StatusCode::CONFLICT,
            format!("This thread moved to {}. Continue it there.", h.label),
        )),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn option_asks_for_a_project_only_without_one_of_the_same_name() {
        let p = |n: &str| ProjectChoice {
            id: format!("prj_{n}"),
            name: n.into(),
            root_path: format!("/r/{n}"),
        };
        let o = option_for(
            "env_b",
            "Build box",
            "Demo",
            Some(vec![p("Demo"), p("Other")]),
        );
        assert!(
            !o.project_selection_required && o.reason.is_none() && o.project_choices.is_empty()
        );
        let o = option_for("env_b", "Build box", "Demo", Some(vec![p("Other")]));
        assert!(o.project_selection_required);
        assert_eq!(o.project_choices.len(), 1);
        let o = option_for("env_b", "Build box", "Demo", None);
        assert_eq!(
            o.reason.as_deref(),
            Some("Build box is not reachable right now.")
        );
    }

    /// The folder of a clone is one name, from the address or else from the project.
    #[test]
    fn a_clone_is_named_after_its_repository() {
        for (url, want) in [
            ("git@host:notes.git", "notes"),
            ("git@github.com:o/r.git", "r"),
            ("https://x.dev/a/demo.git", "demo"),
            ("https://x.dev/a/demo/", "demo"),
            ("https://x.dev/a/..", "fallback"),
        ] {
            let got = clone_folder_name(url, "fallback");
            assert_eq!(got.as_deref(), Ok(want), "{url}");
        }
        assert!(clone_folder_name("..", "../x").is_err());
        assert!(clone_folder_name("..", "").is_err());
    }

    /// A folder of that name is used only when it is a clone of the same address.
    #[test]
    fn a_clone_never_takes_the_folder_of_another_project() {
        let parent = tempfile::tempdir().unwrap();
        let url = "git@host:notes.git";
        let place = || clone_place(parent.path(), "notes", url);
        let notes = parent.path().join("notes");
        assert_eq!(place(), (notes.clone(), false));
        // The user's own notes, without git.
        std::fs::create_dir(&notes).unwrap();
        let second = parent.path().join("notes-2");
        assert_eq!(place(), (second.clone(), false));
        let git = |dir: &std::path::Path, args: &[&str]| {
            let out = fondation_git::git_command(dir).args(args).output().unwrap();
            assert!(out.status.success(), "{out:?}");
        };
        // Another repository of that name.
        git(&notes, &["init", "-q"]);
        git(&notes, &["remote", "add", "origin", "git@other:notes.git"]);
        assert_eq!(place(), (second.clone(), false));
        // The clone made before.
        std::fs::create_dir(&second).unwrap();
        git(&second, &["init", "-q"]);
        git(&second, &["remote", "add", "origin", url]);
        assert_eq!(place(), (second, true));
        git(&notes, &["remote", "set-url", "origin", url]);
        assert_eq!(place(), (notes, true));
    }

    #[test]
    fn exported_messages_keep_user_and_assistant_text_only() {
        let it = |k: TurnItemKind| TurnItem {
            id: "i".into(),
            thread_id: "t".into(),
            run_id: "r".into(),
            ordinal: 1,
            created_at_ms: 0,
            updated_at_ms: 0,
            kind: k,
        };
        let items = vec![
            it(TurnItemKind::UserMessage {
                text: "hi".into(),
                attachments: vec![],
                is_steer: false,
                sender: None,
            }),
            it(TurnItemKind::Reasoning {
                text: "think".into(),
                duration_ms: None,
                collapsed: false,
            }),
            it(TurnItemKind::AssistantMessage {
                text: "hello".into(),
                streaming: false,
            }),
            it(TurnItemKind::AssistantMessage {
                text: " ".into(),
                streaming: false,
            }),
        ];
        let m = exported_messages(&items);
        assert_eq!(m.len(), 2);
        assert_eq!((m[0].role.as_str(), m[1].text.as_str()), ("user", "hello"));
    }

    fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
        let id = fondation_auth::HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(fondation_store::FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(fondation_auth::AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(
            id,
            store,
            assets,
            Arc::new(fondation_providers::ProviderRegistry::default()),
            0,
        )
    }

    #[test]
    fn receive_imports_messages_and_marks_a_limited_arrival() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        rt.dispatch(CommandEnvelope {
            idempotency_key: "p".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj_d".into(),
                name: "Demo".into(),
                root_path: dir.path().display().to_string(),
            },
        })
        .unwrap();
        let body = ReceiveBody {
            source_environment_id: "env_a".into(),
            source_label: "Studio".into(),
            title: "Ship".into(),
            project_id: None,
            project_name: "Demo".into(),
            provider_instance_id: None,
            model_id: None,
            messages: vec![
                ImportedMessage {
                    role: "user".into(),
                    text: "hi".into(),
                },
                ImportedMessage {
                    role: "assistant".into(),
                    text: "hello".into(),
                },
            ],
            limited: true,
            clone_remote_url: None,
        };
        let tid = receive(&rt, body).unwrap();
        let page = rt.store.get_thread_page(&tid, None, 50).unwrap();
        let texts: Vec<_> = page
            .items
            .iter()
            .filter_map(|i| match &i.kind {
                TurnItemKind::UserMessage { text, .. }
                | TurnItemKind::AssistantMessage { text, .. } => Some(text.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(texts, vec!["hi".to_string(), "hello".to_string()]);
        let a = load_arrival(&rt, &tid).unwrap();
        assert!(a.limited);
        assert_eq!(a.after_ordinal, page.items.last().unwrap().ordinal);
        // Unknown project name: the user must choose one.
        let mut b2 = ReceiveBody {
            project_name: "Other".into(),
            ..serde_json::from_value(
                json!({"source_environment_id":"e","source_label":"S","title":"t","messages":[]}),
            )
            .unwrap()
        };
        b2.limited = false;
        assert!(receive(&rt, b2).is_err());
    }

    #[test]
    fn a_message_keeps_a_pending_move_here_and_a_moved_thread_refuses_it() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let h = |state: &str| Handoff {
            handoff_id: "ho_1".into(),
            state: state.into(),
            environment_id: "env_b".into(),
            label: "Build box".into(),
            thread_id: None,
            project_id: None,
            add_project: false,
            last_error: None,
            after_ordinal: 0,
        };
        let send = serde_json::from_value::<OrchestrationCommand>(json!({"type":"send_turn","thread_id":"t1","run_id":"r","text":"x","attachments":[],"model_id":null,"provider_instance_id":null,"runtime_mode":null,"interaction_mode":null})).unwrap();
        save(&rt, "t1", Some(&h("pending")));
        assert!(send_refusal(&rt, &send).is_none());
        assert!(load(&rt, "t1").is_none());
        save(&rt, "t1", Some(&h("departed")));
        let (code, msg) = send_refusal(&rt, &send).unwrap();
        assert_eq!(code, StatusCode::CONFLICT);
        assert!(msg.contains("Build box"));
    }
}
