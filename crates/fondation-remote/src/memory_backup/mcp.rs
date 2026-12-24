//! `fondation-memory`: the MCP server agents use to read the conversation backup
//! (`/mcp/memory/{thread_id}`, streamable HTTP JSON-RPC, bearer token shared with
//! `fondation-browser` and `fondation-devices`). Every call is written to the access log.

use std::sync::Arc;

use axum::Json;
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use serde_json::{Value, json};

use super::{MemoryBackup, SERVER_NAME};

/// Longest file `memory_get` returns (characters); the rest is cut with a marker.
const GET_MAX_CHARS: usize = 60_000;

/// Backup tools, then the central memory tools (#15) that the settings leave open.
fn tool_list(svc: &MemoryBackup) -> Value {
    let mut v = backup_tool_list();
    if let Value::Array(a) = &mut v {
        a.extend(super::central::tools::tool_list(svc.runtime().as_ref()));
    }
    fondation_providers::session_mcp::declare_reads(
        &mut v,
        &[
            "memory_search",
            "memory_get",
            "memory_recent",
            "memory_recall",
        ],
    );
    v
}

fn backup_tool_list() -> Value {
    json!([
        {
            "name": "memory_search",
            "description": "Full-text search of the user's backed-up past conversations, project MEMORY.md files and notes. Returns snippets with the thread title, date, path and a fondation://thread link.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": { "type": "string", "description": "Words to look for (quotes for a phrase)." },
                    "project": { "type": "string", "description": "Only this project (name)." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 50, "default": 10 }
                },
                "required": ["query"]
            }
        },
        {
            "name": "memory_get",
            "description": "Full Markdown of one backed-up thread (by thread_id) or of a file of the memory repository (by path, e.g. projects/<project>/MEMORY.md).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "thread_id": { "type": "string" },
                    "path": { "type": "string" }
                }
            }
        },
        {
            "name": "memory_recent",
            "description": "Most recently updated backed-up threads (title, date, path, id).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string" },
                    "n": { "type": "integer", "minimum": 1, "maximum": 50, "default": 10 }
                }
            }
        },
        {
            "name": "memory_note",
            "description": "Save the summary of a session in notes/ of the memory repository. Other agents find it with memory_search only: a fact, a decision or a preference goes to memory_remember. Never put secrets in a note: they are masked anyway.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": { "type": "string" },
                    "text": { "type": "string" }
                },
                "required": ["title", "text"]
            }
        }
    ])
}

fn text_result(text: impl Into<String>, is_error: bool) -> Value {
    json!({ "content": [{ "type": "text", "text": text.into() }], "isError": is_error })
}

fn arg<'a>(args: &'a Value, k: &str) -> Option<&'a str> {
    args.get(k)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn num(args: &Value, k: &str, default: usize) -> usize {
    args.get(k)
        .and_then(Value::as_u64)
        .map(|n| n as usize)
        .unwrap_or(default)
        .clamp(1, 50)
}

pub async fn call_tool(
    svc: &Arc<MemoryBackup>,
    thread_id: &str,
    name: &str,
    args: &Value,
) -> Value {
    let svc2 = Arc::clone(svc);
    let (name_s, args_c, tid) = (name.to_string(), args.clone(), thread_id.to_string());
    let r = tokio::task::spawn_blocking(move || run_tool(&svc2, &tid, &name_s, &args_c)).await;
    match r {
        Ok(Ok(v)) => text_result(v, false),
        Ok(Err(e)) => text_result(e, true),
        Err(e) => text_result(e.to_string(), true),
    }
}

impl MemoryBackup {
    fn runtime(&self) -> Option<Arc<crate::FondationRuntime>> {
        self.rt.as_ref().and_then(std::sync::Weak::upgrade)
    }
}

fn run_tool(
    svc: &MemoryBackup,
    thread_id: &str,
    name: &str,
    args: &Value,
) -> Result<String, String> {
    let rt = svc.runtime();
    if let Some(rt) = &rt
        && let Some(why) = crate::main_chat::tools::tool_refusal(rt, thread_id, name)
    {
        return Err(why);
    }
    // `memory_recall` answers with the memories of the project only.
    if name != "memory_recall"
        && let Some(rt) = &rt
        && super::central::audience::is_outside_turn(rt, thread_id)
    {
        return Err(super::central::audience::REFUSED.into());
    }
    match name {
        n if super::central::tools::NAMES.contains(&n) => {
            let rt = rt.ok_or("The daemon is stopping.")?;
            super::central::tools::run(&rt, thread_id, n, args)
        }
        "memory_search" => {
            let q = arg(args, "query").ok_or("memory_search needs a query.")?;
            let project = arg(args, "project");
            let hits = svc.search(q, project, num(args, "limit", 10))?;
            svc.log_access(
                thread_id,
                name,
                &format!(
                    "{}{}",
                    super::central::loggable(q),
                    project
                        .map(|p| format!(" (project {p})"))
                        .unwrap_or_default()
                ),
                hits.len() as u32,
            );
            Ok(serde_json::to_string_pretty(&json!({ "hits": hits })).unwrap_or_default())
        }
        "memory_get" => {
            let (path, text) = svc.get(arg(args, "thread_id"), arg(args, "path"))?;
            svc.log_access(thread_id, name, &path, 1);
            let mut out: String = text.chars().take(GET_MAX_CHARS).collect();
            if text.chars().count() > GET_MAX_CHARS {
                out.push_str("\n\n[… truncated]");
            }
            Ok(format!("{path}\n\n{out}"))
        }
        "memory_recent" => {
            if !svc.repo_ready() {
                return Err(super::NOT_CONFIGURED.into());
            }
            let project = arg(args, "project").map(|p| super::render::slug(p, 40));
            let n = num(args, "n", 10);
            let list: Vec<Value> = svc
                .threads()
                .into_iter()
                .filter(|m| {
                    project
                        .as_ref()
                        .is_none_or(|p| super::render::slug(&m.project, 40) == *p)
                })
                .take(n)
                .map(|m| {
                    json!({
                        "threadId": m.id,
                        "title": m.title,
                        "project": m.project,
                        "created": m.created,
                        "updated": m.updated,
                        "path": m.path,
                        "link": format!("fondation://thread/{}", m.id),
                    })
                })
                .collect();
            svc.log_access(
                thread_id,
                name,
                project.as_deref().unwrap_or("all projects"),
                list.len() as u32,
            );
            Ok(serde_json::to_string_pretty(&json!({ "threads": list })).unwrap_or_default())
        }
        "memory_note" => {
            let title = arg(args, "title").ok_or("memory_note needs a title.")?;
            let text = arg(args, "text").ok_or("memory_note needs a text.")?;
            // The note is masked when written; a password in a sentence would stay readable.
            let masked = super::redact::redact(text, &[]).replace(super::redact::MASK, "");
            if let Some(why) = fondation_memory::guard::refusal(title, &masked) {
                return Err(why.into());
            }
            let path = svc.write_note(title, text)?;
            svc.mark_dirty(thread_id);
            svc.wake();
            svc.log_access(thread_id, name, &path, 1);
            Ok(format!("Saved {path}. It is pushed with the next backup."))
        }
        other => Err(format!("Unknown tool: {other}")),
    }
}

pub async fn rpc(svc: &Arc<MemoryBackup>, thread_id: &str, msg: Value) -> Option<Value> {
    let id = msg.get("id").cloned()?;
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let result = match method {
        "initialize" => {
            let version = params
                .get("protocolVersion")
                .and_then(Value::as_str)
                .unwrap_or("2025-03-26");
            Ok(json!({
                "protocolVersion": version,
                "capabilities": { "tools": { "listChanged": false } },
                "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
                "instructions": svc.runtime().map(|rt| super::central::tools::note(&rt)),
            }))
        }
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tool_list(svc) })),
        "tools/call" => {
            let name = params
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let args = params
                .get("arguments")
                .cloned()
                .filter(Value::is_object)
                .unwrap_or(json!({}));
            if !svc.config().agent_memory {
                Ok(text_result(
                    "Memory for agents is turned off in Settings > Memory.",
                    true,
                ))
            } else {
                Ok(call_tool(svc, thread_id, &name, &args).await)
            }
        }
        other => Err(json!({ "code": -32601, "message": format!("Unknown method: {other}") })),
    };
    Some(match result {
        Ok(r) => json!({ "jsonrpc": "2.0", "id": id, "result": r }),
        Err(e) => json!({ "jsonrpc": "2.0", "id": id, "error": e }),
    })
}

pub async fn handle(
    svc: &Arc<MemoryBackup>,
    thread_id: &str,
    headers: &HeaderMap,
    body: Value,
) -> Response {
    if !crate::agent_tokens::authorized(headers, thread_id) {
        return crate::agent_tokens::unauthorized();
    }
    if let Value::Array(items) = body {
        let mut out = Vec::new();
        for item in items {
            if let Some(r) = rpc(svc, thread_id, item).await {
                out.push(r);
            }
        }
        return if out.is_empty() {
            StatusCode::ACCEPTED.into_response()
        } else {
            Json(Value::Array(out)).into_response()
        };
    }
    match rpc(svc, thread_id, body).await {
        Some(r) => Json(r).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    }
}
