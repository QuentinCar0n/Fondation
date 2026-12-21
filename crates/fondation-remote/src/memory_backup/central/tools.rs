//! Central memory tools of the `fondation-memory` MCP server, for every provider:
//! `memory_recall` (hybrid search), `memory_remember` (explicit write), `memory_forget`
//! (marks a memory no longer true; the user's own memories are theirs to change).

use std::sync::Arc;

use fondation_memory::{Kind, NewMemory, Scope};
use serde_json::{Value, json};

use super::inject::{agent_of, turn_scopes};
use super::shared;
use crate::FondationRuntime;

pub const NAMES: &[&str] = &["memory_recall", "memory_remember", "memory_forget"];

pub fn tool_list() -> Vec<Value> {
    vec![
        json!({
            "name": "memory_recall",
            "description": "Search what Fondation remembers for this user, this project and this thread: facts, preferences, procedures and past events shared by every agent and provider. Returns the newest valid memories with their id, scope and source.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": { "type": "string", "description": "What to look for, in any language." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 30, "default": 8 }
                },
                "required": ["query"]
            }
        }),
        json!({
            "name": "memory_remember",
            "description": "Save one durable, self-contained fact, preference or procedure for every future agent (not a summary of the conversation). Give a short subject (\"test command\", \"reply language\") so a newer memory on the same subject replaces the old one. Never secrets, never health information.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "text": { "type": "string", "description": "One or two sentences, at most 1000 characters." },
                    "subject": { "type": "string" },
                    "kind": { "type": "string", "enum": ["semantic", "procedural", "episodic"], "default": "semantic" },
                    "scope": { "type": "string", "enum": ["project", "user", "thread", "agent"], "default": "project", "description": "project: this project only; user: everywhere; thread: this conversation; agent: this bot." }
                },
                "required": ["text"]
            }
        }),
        json!({
            "name": "memory_forget",
            "description": "Mark a memory (by id, from memory_recall or the injected memory block) as no longer true. It stays in the history; memories the user wrote can only be changed by the user.",
            "inputSchema": {
                "type": "object",
                "properties": { "id": { "type": "string" } },
                "required": ["id"]
            }
        }),
    ]
}

fn arg<'a>(args: &'a Value, k: &str) -> Option<&'a str> {
    args.get(k)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// Runs one of [`NAMES`] (blocking: call from `spawn_blocking`).
pub fn run(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    name: &str,
    args: &Value,
) -> Result<String, String> {
    let c = shared(rt).ok_or("The memory store could not open.")?;
    let (project, scopes) = turn_scopes(rt, thread_id);
    let log = |detail: &str, n: usize| {
        super::super::global(rt).log_access(thread_id, name, detail, n as u32);
    };
    match name {
        "memory_recall" => {
            let q = arg(args, "query").ok_or("memory_recall needs a query.")?;
            let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(8) as usize;
            let hits = c.recall(q, scopes, limit.clamp(1, 30));
            log(q, hits.len());
            let list: Vec<Value> = hits
                .iter()
                .map(|h| {
                    let m = &h.memory;
                    json!({
                        "id": m.id, "text": m.text, "scope": m.scope, "kind": m.kind,
                        "subject": m.subject, "source": m.source, "validFrom": m.valid_from,
                        "byUser": m.written_by_user(),
                    })
                })
                .collect();
            Ok(serde_json::to_string_pretty(&json!({ "memories": list })).unwrap_or_default())
        }
        "memory_remember" => {
            let text = arg(args, "text").ok_or("memory_remember needs a text.")?;
            let kind = arg(args, "kind")
                .and_then(Kind::parse)
                .unwrap_or(Kind::Semantic);
            let scope = match arg(args, "scope").unwrap_or("project") {
                "user" => Scope::User,
                "thread" => Scope::Thread(thread_id.into()),
                "agent" => Scope::Agent(
                    agent_of(rt, thread_id).ok_or("This thread is not a bot's: no agent scope.")?,
                ),
                _ => match project {
                    Some(p) => Scope::Project(p),
                    None => Scope::User,
                },
            };
            let m = NewMemory::new(scope.key(), kind, text)
                .subject(arg(args, "subject").unwrap_or(""))
                .source(thread_id)
                .confidence(0.7);
            let out = c.write(m)?;
            log(&format!("{} ({})", out.memory.id, scope.key()), 1);
            Ok(if out.duplicate {
                format!("Already remembered as {}.", out.memory.id)
            } else if out.memory.status == fondation_memory::Status::Pending {
                format!(
                    "Saved as {}, waiting for the user's approval: it would replace a memory the user wrote.",
                    out.memory.id
                )
            } else if let Some(old) = out.superseded {
                format!("Saved as {}; it replaces {old}.", out.memory.id)
            } else {
                format!("Saved as {}.", out.memory.id)
            })
        }
        "memory_forget" => {
            let id = arg(args, "id").ok_or("memory_forget needs an id.")?;
            let m = c.store.get(id).map_err(|e| e.to_string())?;
            if !scopes.contains(&m.scope) {
                return Err("This memory is not visible from this thread.".into());
            }
            if m.written_by_user() {
                return Err("The user wrote this memory: ask them to change it in Memory.".into());
            }
            c.store
                .forget(id, crate::now_ms())
                .map_err(|e| e.to_string())?;
            log(id, 1);
            Ok(format!("{id} is no longer valid (kept in the history)."))
        }
        other => Err(format!("Unknown tool: {other}")),
    }
}
