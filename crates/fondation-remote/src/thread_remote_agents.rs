//! Subagents delegated to a linked machine (a task in a linked
//! environment opens there, "Opens a read-only view of this agent's thread on <machine>").
//!
//! - `POST /api/threads/{id}/remote-agents` `{ environment_id, title, prompt }`: starts the task on
//!   the linked machine (its `/api/remote-agents/start`), then adds a `subagent` card to the parent
//!   thread whose child thread is the one on the other machine.
//! - `GET  /api/threads/{id}/remote-agents`: the delegated tasks of a thread with their machine;
//!   each status is read again from the other machine and written back to the card when it changed.
//! - `POST /api/remote-agents/start` (receiving machine): creates the thread in the project of the
//!   same name (else the first project) and sends the prompt.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_protocol::{
    CommandEnvelope, DomainEvent, OrchestrationCommand, TurnItem, TurnItemKind,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::FondationRuntime;

type ApiErr = (StatusCode, String);

pub fn thread_remote_agents_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route(
            "/api/threads/{thread_id}/remote-agents",
            get(api_list).post(api_delegate),
        )
        .route("/api/remote-agents/start", post(api_start))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteAgent {
    pub item_id: String,
    pub subagent_id: String,
    pub environment_id: String,
    pub label: String,
    pub child_thread_id: String,
    pub role: String,
    pub status: String,
}

fn key(thread_id: &str) -> String {
    format!("remote_agents:{thread_id}")
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn load(rt: &FondationRuntime, thread_id: &str) -> Vec<RemoteAgent> {
    rt.store
        .get_kv(&key(thread_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

fn save(rt: &FondationRuntime, thread_id: &str, list: &[RemoteAgent]) {
    let _ = rt.store.put_kv(&key(thread_id), &json!(list), now_ms());
}

/// Subagent status of a run state, as the card shows it.
pub fn status_of(rs: &Value) -> String {
    match rs.get("kind").and_then(Value::as_str).unwrap_or("") {
        "starting" | "running" | "compacting" | "awaiting_checkpoint" => "running",
        "awaiting_input" | "awaiting_approval" => "waiting",
        "completed" => "completed",
        "failed" | "error" => "failed",
        "cancelled" => "cancelled",
        "idle" => "idle",
        _ => "running",
    }
    .into()
}

/// A client for the linked machine `env_id`, with the token this daemon holds for it.
fn client(rt: &FondationRuntime, env_id: &str, ms: u64) -> Option<reqwest::Client> {
    crate::peer_tokens::client(rt, env_id, std::time::Duration::from_millis(ms))
}

fn upsert_item(rt: &FondationRuntime, item: TurnItem) -> Result<(), String> {
    let thread_id = item.thread_id.clone();
    // C14: the ordinal is checked under the dispatch lock (a known item keeps its own, a new one
    // whose ordinal another item took gets the next free one).
    rt.commit_projection(
        &format!("remote_agent_{}", uuid::Uuid::now_v7().simple()),
        &thread_id,
        |state| {
            let mut command =
                fondation_protocol::OrchestrationCommand::ProviderItemUpserted { item };
            crate::item_ordinal::normalize(&rt.store, state, &mut command);
            let fondation_protocol::OrchestrationCommand::ProviderItemUpserted { item } = command
            else {
                return Ok(vec![]);
            };
            Ok(vec![DomainEvent::TurnItemUpserted(item)])
        },
        |e| e,
    )
    .map(|_| ())
}

#[derive(Debug, Deserialize)]
pub struct DelegateBody {
    pub environment_id: String,
    pub title: String,
    pub prompt: String,
}

async fn api_delegate(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<DelegateBody>,
) -> Result<Json<Value>, ApiErr> {
    let page = rt.store.get_thread_page(&thread_id, None, 1).map_err(|_| {
        (
            StatusCode::NOT_FOUND,
            format!("Thread not found: {thread_id}"),
        )
    })?;
    let peer = rt
        .store
        .list_peer_links()
        .ok()
        .and_then(|l| {
            l.into_iter()
                .find(|p| p.environment_id == body.environment_id)
        })
        .ok_or((
            StatusCode::NOT_FOUND,
            "That machine is not linked.".to_string(),
        ))?;
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let project_name = st
        .projects
        .get(&page.thread.project_id)
        .map(|p| p.name.clone())
        .unwrap_or_default();
    let c = client(&rt, &peer.environment_id, 8000).ok_or((
        StatusCode::INTERNAL_SERVER_ERROR,
        "Could not start the agent.".to_string(),
    ))?;
    let resp = c
        .post(format!("{}/api/remote-agents/start", peer.endpoint.trim_end_matches('/')))
        .json(&json!({ "project_name": project_name, "title": body.title, "prompt": body.prompt, "provider_instance_id": page.thread.provider_instance_id, "model_id": page.thread.model_id }))
        .send()
        .await
        .map_err(|_| (StatusCode::BAD_GATEWAY, format!("{} did not answer.", peer.name)))?;
    let ok = resp.status().is_success();
    let v: Value = resp.json().await.unwrap_or(Value::Null);
    let child = v
        .get("thread_id")
        .and_then(Value::as_str)
        .filter(|_| ok)
        .ok_or((
            StatusCode::BAD_GATEWAY,
            v.get("message")
                .and_then(Value::as_str)
                .unwrap_or("Could not start the agent.")
                .to_string(),
        ))?
        .to_string();
    let now = now_ms();
    let ordinal = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|s| s.next_ordinal.get(&thread_id).copied())
        .unwrap_or(1)
        .max(page.items.last().map(|i| i.ordinal + 1).unwrap_or(1));
    let subagent_id = format!("rsa_{}", uuid::Uuid::now_v7().simple());
    let item = TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: thread_id.clone(),
        run_id: "run_remote_agent".into(),
        ordinal,
        created_at_ms: now,
        updated_at_ms: now,
        kind: TurnItemKind::Subagent {
            subagent_id: subagent_id.clone(),
            role: body.title.clone(),
            child_thread_id: Some(child.clone()),
            status: "running".into(),
            title: None,
            started_at_ms: None,
            ended_at_ms: None,
            pending_request_kind: None,
        },
    };
    let item_id = item.id.clone();
    upsert_item(&rt, item).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let agent = RemoteAgent {
        item_id,
        subagent_id,
        environment_id: peer.environment_id.clone(),
        label: peer.name.clone(),
        child_thread_id: child,
        role: body.title,
        status: "running".into(),
    };
    let mut list = load(&rt, &thread_id);
    list.push(agent.clone());
    save(&rt, &thread_id, &list);
    Ok(Json(json!({ "agent": agent })))
}

async fn api_list(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Value>, ApiErr> {
    let mut list = load(&rt, &thread_id);
    let mut changed = false;
    for a in list
        .iter_mut()
        .filter(|a| a.status == "running" || a.status == "waiting")
    {
        let Some(peer) = rt
            .store
            .list_peer_links()
            .ok()
            .and_then(|l| l.into_iter().find(|p| p.environment_id == a.environment_id))
        else {
            continue;
        };
        let Some(c) = client(&rt, &peer.environment_id, 1500) else {
            continue;
        };
        let Ok(r) = c
            .get(format!("{}/api/shell", peer.endpoint.trim_end_matches('/')))
            .send()
            .await
        else {
            continue;
        };
        let shell: Value = r.json().await.unwrap_or(Value::Null);
        let Some(t) = shell
            .get("active_threads")
            .and_then(Value::as_array)
            .and_then(|ts| {
                ts.iter()
                    .find(|t| t.get("id").and_then(Value::as_str) == Some(&a.child_thread_id))
            })
        else {
            continue;
        };
        let s = status_of(t.get("run_state").unwrap_or(&Value::Null));
        if s != a.status {
            a.status = s.clone();
            changed = true;
            // By id (C13: the page cap of 200 missed older cards).
            let item = rt
                .store
                .get_item(&a.item_id)
                .ok()
                .flatten()
                .filter(|i| i.thread_id == thread_id);
            if let Some(mut item) = item {
                if let TurnItemKind::Subagent { status, .. } = &mut item.kind {
                    *status = s;
                }
                item.updated_at_ms = now_ms();
                let _ = upsert_item(&rt, item);
            }
        }
    }
    if changed {
        save(&rt, &thread_id, &list);
    }
    Ok(Json(json!({ "agents": list })))
}

#[derive(Debug, Deserialize)]
pub struct StartBody {
    pub project_name: String,
    pub title: String,
    pub prompt: String,
    /// The parent thread's provider and model, kept when this machine has that provider.
    #[serde(default)]
    pub provider_instance_id: Option<String>,
    #[serde(default)]
    pub model_id: Option<String>,
}

async fn api_start(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<StartBody>,
) -> Result<Json<Value>, ApiErr> {
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    // A bot's project is reserved for its bot, even when it carries the same name.
    let named = st.projects.values().filter(|p| p.name == body.project_name);
    let project =
        fondation_orchestrator::default_project(named, &|id: &str| rt.is_reserved_project(id))
            .or_else(|| {
                fondation_orchestrator::default_project(st.projects.values(), &|id: &str| {
                    rt.is_reserved_project(id)
                })
            })
            .ok_or((
                StatusCode::CONFLICT,
                "This machine has no project for the agent.".to_string(),
            ))?
            .clone();
    let provider = body
        .provider_instance_id
        .clone()
        .filter(|p| rt.providers.get(p).is_some())
        .unwrap_or_else(|| project.default_provider_instance_id.clone());
    let thread_id = format!("thr_{}", uuid::Uuid::new_v4().simple());
    let bad = |e: String| (StatusCode::BAD_REQUEST, e);
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("remote_agent_create_{thread_id}"),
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
            link_origin: Some("delegate-remote".into()),
            is_side_chat: false,
        },
    })
    .map_err(bad)?;
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("remote_agent_send_{thread_id}"),
        command: OrchestrationCommand::SendTurn {
            thread_id: thread_id.clone(),
            run_id: format!("run_{}", uuid::Uuid::now_v7().simple()),
            text: body.prompt,
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: None,
        },
    })
    .map_err(bad)?;
    Ok(Json(json!({ "thread_id": thread_id })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn status_follows_the_run_state() {
        assert_eq!(status_of(&json!({"kind": "running"})), "running");
        assert_eq!(status_of(&json!({"kind": "completed"})), "completed");
        assert_eq!(status_of(&json!({"kind": "awaiting_input"})), "waiting");
        assert_eq!(status_of(&json!({"kind": "failed"})), "failed");
    }
}
