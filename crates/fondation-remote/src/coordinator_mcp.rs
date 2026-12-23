//! `fondation-agents` (#12): the MCP server a coordinator chat uses to run sub-agents
//! (`/mcp/agents/{thread_id}`, streamable HTTP JSON-RPC, the thread's agent bearer token).
//!
//! The path's thread is the coordinator, checked against the token: it reaches only its own
//! children, except `chats_overview`, which reads the titles and states of every active chat of
//! the daemon and changes nothing. A sub-agent never gets this server (one level only), and a
//! chat gets it only in coordinator mode.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use fondation_ext_api::TurnCtx;
use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, ThreadMode, ThreadSummary, TurnItemKind,
};
use fondation_providers::{SessionMcp, SessionMcpServer};
use fondation_runtime::thread::overview;
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

pub const SERVER_NAME: &str = "fondation-agents";

/// Chats `chats_overview` returns by default: it lands in a model's context.
const OVERVIEW_LIMIT: usize = 50;

/// The coordinator's instruction note (spec 2.1), with the owner's decisions 3 and 7.
pub const NOTE: &str = "You coordinate this chat and keep it free. Answer quick questions yourself in a few sentences. For any work that needs tools, files or more than about 30 seconds, call `agent_start` (fondation-agents) and reply in one line. Never do long work in this thread. A finished sub-agent shows a result card in the chat: talk about it only when the user asks. Answer a sub-agent's approval or question with `agent_answer` only when the user explicitly told you to, and quote that instruction.";

pub fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/agents/{thread_id}")
}

/// What a turn of `thread_id` gets: the server and the note in coordinator mode, nothing
/// otherwise (a normal chat, a sub-agent).
pub fn session_for(rt: &Arc<FondationRuntime>, ctx: &TurnCtx) -> SessionMcp {
    if ctx.native {
        return SessionMcp::default();
    }
    let coordinates = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|s| s.threads.get(&ctx.thread_id).cloned())
        .is_some_and(|t| is_coordinator(&t));
    if !coordinates {
        return SessionMcp::default();
    }
    SessionMcp {
        servers: vec![SessionMcpServer {
            name: SERVER_NAME.into(),
            url: endpoint(ctx.http_port, &ctx.thread_id),
            headers: vec![(
                "Authorization".into(),
                crate::agent_tokens::bearer_for(&ctx.thread_id),
            )],
            stdio: None,
        }],
        notes: vec![NOTE.into()],
    }
}

fn is_coordinator(t: &ThreadSummary) -> bool {
    t.mode == ThreadMode::Coordinator
        && t.link_origin.as_deref() != Some(fondation_orchestrator::DELEGATE_ORIGIN)
}

pub fn tool_list() -> Value {
    let agent = json!({ "type": "string", "description": "The sub-agent's thread id (from agent_start or agent_status)." });
    json!([
        {
            "name": "agent_start",
            "description": "Start a sub-agent in the background on a task. It works in the same project folder, shows as a live card in this chat, and its result appears as a report card. At most 4 run at once per chat; more wait to start.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": { "type": "string", "description": "A few words naming the task." },
                    "task": { "type": "string", "description": "Everything the sub-agent needs: it does not see this chat." },
                    "provider": { "type": "string", "description": "Provider instance id. Default: this chat's own." },
                    "model": { "type": "string", "description": "Model id. Default: this chat's model when the provider is the same." }
                },
                "required": ["task"]
            }
        },
        {
            "name": "agent_send",
            "description": "Send a message to one of this chat's sub-agents. A running one gets it after its current step.",
            "inputSchema": {
                "type": "object",
                "properties": { "agent": agent, "text": { "type": "string" } },
                "required": ["agent", "text"]
            }
        },
        {
            "name": "agent_status",
            "description": "Status of this chat's sub-agents (or of one): title, state, elapsed time, what it waits on, its pending requests.",
            "inputSchema": { "type": "object", "properties": { "agent": agent } }
        },
        {
            "name": "agent_stop",
            "description": "Stop a sub-agent's current run.",
            "inputSchema": { "type": "object", "properties": { "agent": agent }, "required": ["agent"] }
        },
        {
            "name": "agent_retry",
            "description": "Start a fresh sub-agent on the same task as an ended one.",
            "inputSchema": { "type": "object", "properties": { "agent": agent }, "required": ["agent"] }
        },
        {
            "name": "agent_answer",
            "description": "Answer a sub-agent's approval (decision: accept, acceptForSession, decline) or question (answer, or answers by question id). Only when the user explicitly told you to: quote that instruction in user_instruction.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "request_id": { "type": "string" },
                    "decision": { "type": "string", "enum": ["accept", "acceptForSession", "decline"] },
                    "answer": { "type": "string" },
                    "answers": { "type": "object" },
                    "user_instruction": { "type": "string", "description": "The user's own words that ask you to answer for the sub-agent." }
                },
                "required": ["request_id", "user_instruction"]
            }
        },
        {
            "name": "chats_overview",
            "description": "Read only: every active chat on this computer, not only this chat's sub-agents. Title, project, provider, state, start and end, what it waits for (approval, question or none). Chats that need the user come first. No message content.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "limit": { "type": "integer", "minimum": 1, "maximum": overview::MAX_LIMIT, "description": "Most chats to return. Default: 50. The counts always cover all of them." }
                }
            }
        }
    ])
}

fn str_arg<'a>(args: &'a Value, k: &str) -> Option<&'a str> {
    args.get(k)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// `agent` must be a child of `coordinator`.
fn own_child<'a>(
    state: &'a OrchestratorState,
    coordinator: &str,
    agent: &str,
) -> Result<&'a ThreadSummary, String> {
    state
        .threads
        .get(agent)
        .filter(|t| {
            t.parent_thread_id.as_deref() == Some(coordinator)
                && t.link_origin.as_deref() == Some(fondation_orchestrator::DELEGATE_ORIGIN)
        })
        .ok_or_else(|| format!("{agent} is not a sub-agent of this chat"))
}

fn status_of(state: &OrchestratorState, child: &ThreadSummary, now: i64) -> Value {
    let card = state.subagent_cards.get(&child.id).map(|c| &c.kind);
    let (status, started, ended, pending) = match card {
        Some(TurnItemKind::Subagent {
            status,
            started_at_ms,
            ended_at_ms,
            pending_request_kind,
            ..
        }) => (
            status.clone(),
            *started_at_ms,
            *ended_at_ms,
            pending_request_kind.clone(),
        ),
        _ => ("unknown".into(), None, None, None),
    };
    let requests: Vec<Value> = state
        .open_requests
        .values()
        .filter(|i| i.thread_id == child.id)
        .map(|i| json!({ "item": i }))
        .collect();
    json!({
        "agent": child.id,
        "title": child.title,
        "status": status,
        "elapsedSeconds": started.map(|s| (ended.unwrap_or(now) - s).max(0) / 1000),
        "waitsOn": pending,
        "pendingRequests": requests,
        "provider": child.provider_instance_id,
    })
}

fn load(rt: &FondationRuntime) -> Result<Arc<OrchestratorState>, String> {
    rt.store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())
}

/// One tool call of the coordinator `coordinator`.
pub async fn call_tool(
    rt: &Arc<FondationRuntime>,
    coordinator: &str,
    name: &str,
    args: &Value,
) -> Result<Value, String> {
    let state = load(rt)?;
    let me = state
        .threads
        .get(coordinator)
        .ok_or_else(|| "this chat no longer exists".to_string())?;
    if !is_coordinator(me) {
        return Err("This chat is not in coordinator mode.".into());
    }
    match name {
        "agent_start" => {
            let task = str_arg(args, "task").ok_or("agent_start needs a task.")?;
            start(rt, me, str_arg(args, "title"), task, args)
        }
        "agent_send" => {
            let agent = str_arg(args, "agent").ok_or("agent_send needs an agent.")?;
            let text = str_arg(args, "text").ok_or("agent_send needs a text.")?;
            let child = own_child(&state, coordinator, agent)?;
            send(rt, me, child, text)
        }
        "agent_status" => {
            let now = now_ms();
            match str_arg(args, "agent") {
                Some(a) => Ok(status_of(&state, own_child(&state, coordinator, a)?, now)),
                None => {
                    let mut kids: Vec<&ThreadSummary> = state
                        .threads
                        .values()
                        .filter(|t| own_child(&state, coordinator, &t.id).is_ok())
                        .collect();
                    kids.sort_by_key(|t| (t.updated_at_ms, t.id.clone()));
                    Ok(json!({
                        "agents": kids.into_iter().map(|t| status_of(&state, t, now)).collect::<Vec<_>>()
                    }))
                }
            }
        }
        "agent_stop" => {
            let agent = str_arg(args, "agent").ok_or("agent_stop needs an agent.")?;
            let child = own_child(&state, coordinator, agent)?;
            let r = rt.dispatch(CommandEnvelope {
                idempotency_key: format!("agents_stop_{}_{}", child.id, now_ms()),
                command: OrchestrationCommand::CancelRun {
                    thread_id: child.id.clone(),
                    reason: "coordinator_stop".into(),
                },
            })?;
            Ok(json!({ "stopped": true, "receipt": r }))
        }
        "agent_retry" => {
            let agent = str_arg(args, "agent").ok_or("agent_retry needs an agent.")?;
            let child = own_child(&state, coordinator, agent)?;
            let task = first_task(rt, &child.id).ok_or("the sub-agent's task was not found")?;
            let mut a = json!({
                "provider": child.provider_instance_id,
            });
            if let Some(m) = &child.model_id {
                a["model"] = json!(m);
            }
            start(rt, me, Some(&child.title), &task, &a)
        }
        "agent_answer" => {
            let request_id =
                str_arg(args, "request_id").ok_or("agent_answer needs a request_id.")?;
            // Owner decision 7: only on an explicit instruction of the user.
            if str_arg(args, "user_instruction").is_none() {
                return Err("Answer for a sub-agent only when the user told you to, and quote that instruction in user_instruction. Otherwise the user answers it in the chat.".into());
            }
            let owner = state
                .open_requests
                .values()
                .find(|i| request_matches(i, request_id))
                .map(|i| i.thread_id.clone())
                .ok_or_else(|| format!("no open request {request_id}"))?;
            own_child(&state, coordinator, &owner)?;
            let mut a = args.clone();
            if let Some(o) = a.as_object_mut() {
                o.insert("sender_thread_id".into(), json!(coordinator));
                o.remove("user_instruction");
            }
            crate::mcp_tools_threads::call_tool(rt, "fondation_pending_request", &a).await
        }
        "chats_overview" => {
            let limit = args
                .get("limit")
                .and_then(Value::as_u64)
                .map_or(OVERVIEW_LIMIT, |n| n as usize);
            let mut v =
                serde_json::to_value(overview::build(&state, limit)).map_err(|e| e.to_string())?;
            v["this_chat"] = json!(coordinator);
            Ok(v)
        }
        other => Err(format!("Unknown tool: {other}")),
    }
}

fn request_matches(i: &fondation_protocol::TurnItem, id: &str) -> bool {
    i.id == id
        || matches!(&i.kind,
            TurnItemKind::ApprovalRequest { request_id, .. }
            | TurnItemKind::UserInputRequest { request_id, .. }
            | TurnItemKind::SecretRequest { request_id, .. }
            | TurnItemKind::FeedbackRequest { request_id, .. } if request_id == id)
}

/// `agent_start` (and `agent_retry`): a `DelegateSubagent` on the coordinator's provider and
/// model unless the call names others (owner decision 2), in the shared checkout (decision 5).
fn start(
    rt: &Arc<FondationRuntime>,
    me: &ThreadSummary,
    title: Option<&str>,
    task: &str,
    args: &Value,
) -> Result<Value, String> {
    let provider = str_arg(args, "provider")
        .map(String::from)
        .unwrap_or_else(|| me.provider_instance_id.clone());
    let model = str_arg(args, "model").map(String::from).or_else(|| {
        (provider == me.provider_instance_id)
            .then(|| me.model_id.clone())
            .flatten()
    });
    let child_id = format!("thr_{}", uuid::Uuid::now_v7().simple());
    let receipt = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("del_{child_id}"),
        command: OrchestrationCommand::DelegateSubagent {
            parent_thread_id: me.id.clone(),
            child_thread_id: child_id.clone(),
            role: title.unwrap_or("Agent").chars().take(60).collect(),
            prompt: task.to_string(),
            provider_instance_id: provider.clone(),
            model_id: model,
            use_worktree: false,
        },
    })?;
    let status = load(rt)
        .ok()
        .and_then(
            |s| match s.subagent_cards.get(&child_id).map(|c| c.kind.clone()) {
                Some(TurnItemKind::Subagent { status, .. }) => Some(status),
                _ => None,
            },
        )
        .unwrap_or_else(|| "running".into());
    Ok(json!({
        "agent": child_id,
        "status": status,
        "provider": provider,
        "receipt": receipt,
        "next": "Reply to the user in one line. The card shows progress; the report card shows the result.",
    }))
}

/// `agent_send`: a running child gets it in its queue (after its current step), an idle one
/// starts a turn with it.
fn send(
    rt: &Arc<FondationRuntime>,
    me: &ThreadSummary,
    child: &ThreadSummary,
    text: &str,
) -> Result<Value, String> {
    let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
    let sender = fondation_protocol::QueuedSender {
        attribution: "agent".into(),
        label: Some(me.title.clone()),
        thread_id: Some(me.id.clone()),
        task_id: None,
    };
    let command = if fondation_orchestrator::thread_is_working(&child.run_state) {
        OrchestrationCommand::QueueTurn {
            thread_id: child.id.clone(),
            run_id: run_id.clone(),
            text: text.to_string(),
            attachments: vec![],
            sender: Some(sender),
        }
    } else {
        OrchestrationCommand::SendTurn {
            sender: Some(sender),
            model_options: None,
            thread_id: child.id.clone(),
            run_id: run_id.clone(),
            text: text.to_string(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        }
    };
    let r = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("agents_send_{run_id}"),
        command,
    })?;
    Ok(json!({ "sent": true, "agent": child.id, "receipt": r }))
}

/// The child's first message: the task it was started with.
fn first_task(rt: &FondationRuntime, child: &str) -> Option<String> {
    let page = rt.store.get_thread_page(child, Some(40), 40).ok()?;
    page.items.iter().find_map(|i| match &i.kind {
        TurnItemKind::UserMessage { text, .. } if !text.trim().is_empty() => Some(text.clone()),
        _ => None,
    })
}

fn text_result(text: String, is_error: bool) -> Value {
    json!({ "content": [{ "type": "text", "text": text }], "isError": is_error })
}

pub async fn rpc(rt: &Arc<FondationRuntime>, thread_id: &str, msg: Value) -> Option<Value> {
    let id = msg.get("id").cloned()?;
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let result = match method {
        "initialize" => Ok(json!({
            "protocolVersion": params.get("protocolVersion").and_then(Value::as_str).unwrap_or("2025-03-26"),
            "capabilities": { "tools": { "listChanged": false } },
            "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
            "instructions": NOTE,
        })),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tool_list() })),
        "tools/call" => {
            let name = params.get("name").and_then(Value::as_str).unwrap_or("");
            let args = params
                .get("arguments")
                .cloned()
                .filter(Value::is_object)
                .unwrap_or(json!({}));
            Ok(match call_tool(rt, thread_id, name, &args).await {
                Ok(v) => text_result(serde_json::to_string_pretty(&v).unwrap_or_default(), false),
                Err(e) => text_result(e, true),
            })
        }
        other => Err(json!({ "code": -32601, "message": format!("Unknown method: {other}") })),
    };
    Some(match result {
        Ok(r) => json!({ "jsonrpc": "2.0", "id": id, "result": r }),
        Err(e) => json!({ "jsonrpc": "2.0", "id": id, "error": e }),
    })
}

async fn mcp_post(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    // The token names the thread: a coordinator reaches only its own path.
    if !crate::agent_tokens::authorized(&headers, &thread_id) {
        return crate::agent_tokens::unauthorized();
    }
    if let Value::Array(items) = body {
        let mut out = Vec::new();
        for item in items {
            if let Some(r) = rpc(&rt, &thread_id, item).await {
                out.push(r);
            }
        }
        return if out.is_empty() {
            StatusCode::ACCEPTED.into_response()
        } else {
            Json(Value::Array(out)).into_response()
        };
    }
    match rpc(&rt, &thread_id, body).await {
        Some(r) => Json(r).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    }
}

async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

pub fn router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/mcp/agents/{thread_id}",
        post(mcp_post).get(no_stream).delete(no_stream),
    )
}

#[cfg(test)]
#[path = "coordinator_mcp_tests.rs"]
mod tests;
