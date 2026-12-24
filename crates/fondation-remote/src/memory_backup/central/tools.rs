//! Central memory tools of the `fondation-memory` MCP server, for every provider:
//! `memory_recall` (hybrid search), `memory_remember` (explicit write, active at once only
//! when the person asked for it), `memory_forget` (marks a memory no longer true, when the person
//! asks; the user's own memories are theirs to change).

use std::sync::Arc;

use fondation_memory::store::AddOutcome;
use fondation_memory::{Kind, Memory, NewMemory, Scope, Status};
use serde_json::{Value, json};

use super::audience::{self, Ask};
use super::inject::{agent_of, turn_scopes};
use super::{CentralConfig, shared};
use crate::FondationRuntime;

pub const NAMES: &[&str] = &["memory_recall", "memory_remember", "memory_forget"];

fn config(rt: Option<&Arc<FondationRuntime>>) -> CentralConfig {
    rt.and_then(shared).map(|c| c.config()).unwrap_or_default()
}

/// What a session is told about the memory, with the switches as they are.
pub fn note(rt: &Arc<FondationRuntime>) -> String {
    let cfg = config(Some(rt));
    let read = if cfg.inject {
        "memory_recall finds what is remembered about the user and this project, "
    } else {
        ""
    };
    let save = if cfg.extract {
        "memory_remember saves one durable fact, preference or procedure (with a short subject, so newer facts replace older ones)"
    } else {
        "memory_remember saves one durable fact with a short subject, only when the user asks you to remember it"
    };
    format!(
        "Fondation memory, shared by every agent and provider: {read}{save}, memory_forget marks a wrong one. With a conversation backup, memory_search, memory_get and memory_recent search past conversations and memory_note saves the summary of a session. Never store secrets or health information."
    )
}

/// The tools of a session. Reading is closed while "Give memories to agents" is off.
pub fn tool_list(rt: Option<&Arc<FondationRuntime>>) -> Vec<Value> {
    let mut tools = all_tools();
    if !config(rt).inject {
        tools.retain(|t| t["name"] != "memory_recall");
    }
    tools
}

fn all_tools() -> Vec<Value> {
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
            "description": "Save one durable, self-contained fact, preference or procedure for every future agent (not a summary of the conversation). The subject says what it is about (\"test command\", \"reply language\"): a newer memory on the same subject replaces the old one, so two facts that are both true need two subjects (\"staging port\", \"production port\"). To correct a memory you have read, give its id in replaces. What the user did not ask you to remember waits for their approval. Never secrets, never health information.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "text": { "type": "string", "description": "One or two sentences, at most 1000 characters." },
                    "subject": { "type": "string", "description": "Two to four words naming what the memory is about, not its value." },
                    "replaces": { "type": "string", "description": "Id of the memory this one corrects, from memory_recall or the injected memory block." },
                    "kind": { "type": "string", "enum": ["semantic", "procedural", "episodic"], "default": "semantic" },
                    "scope": { "type": "string", "enum": ["project", "user", "thread", "agent"], "default": "project", "description": "project: this project only; user: everywhere; thread: this conversation; agent: this bot. A correction keeps the scope of the memory it replaces unless you give one." }
                },
                "required": ["text", "subject"]
            }
        }),
        json!({
            "name": "memory_forget",
            "description": "Mark a memory (by id, from memory_recall or the injected memory block) as no longer true, when the user asks to forget it or when it is a proposal of this thread that still waits. It stays in the history; memories the user wrote can only be changed by the user.",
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

/// What `memory_remember` tells the agent, with the close memories it may have outdated.
fn remembered(out: &AddOutcome, similar: &[Memory]) -> String {
    let id = &out.memory.id;
    let mut text = match (out.memory.status, &out.superseded, out.duplicate) {
        (Status::Rejected, _, _) => {
            return format!("Not saved: the user declined this memory ({id}).");
        }
        (Status::Pending, _, _) => {
            let replaces = match &out.memory.replaces {
                Some(old) => format!(" Once approved, it replaces {old}."),
                None => String::new(),
            };
            format!(
                "Saved as {id}, waiting for the user's approval in Memory. No agent gets it before.{replaces}"
            )
        }
        (_, Some(old), _) => format!("Saved as {id}; it replaces {old}."),
        (_, None, true) => format!("Already remembered as {id}."),
        (_, None, false) => format!("Saved as {id}."),
    };
    if !similar.is_empty() {
        text.push_str(
            "\nClose memories are still active. If yours corrects one of them, call memory_remember again with the same text and subject and that id in replaces; leave the ones that are also true.",
        );
        for m in similar {
            text.push_str(&format!(
                "\n- {} ({}, subject: {}) {}",
                m.id,
                super::scope_kind(&m.scope),
                if m.subject.is_empty() {
                    "none"
                } else {
                    &m.subject
                },
                m.text.replace('\n', " ")
            ));
        }
    }
    text
}

/// Runs one of [`NAMES`] (blocking: call from `spawn_blocking`).
pub fn run(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    name: &str,
    args: &Value,
) -> Result<String, String> {
    if name != "memory_recall" && audience::is_outside_turn(rt, thread_id) {
        return Err(audience::REFUSED.into());
    }
    let c = shared(rt).ok_or("The memory store could not open.")?;
    let cfg = c.config();
    if name == "memory_recall" && !cfg.inject {
        return Err("The user turned off \"Give memories to agents\" in Memory.".into());
    }
    let (project, scopes) = turn_scopes(rt, thread_id);
    let log = |detail: &str, n: usize| {
        super::super::global(rt).log_access(thread_id, name, detail, n as u32);
    };
    match name {
        "memory_recall" => {
            let q = arg(args, "query").ok_or("memory_recall needs a query.")?;
            let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(8) as usize;
            let hits = c.recall(q, scopes, limit.clamp(1, 30));
            let ids: Vec<String> = hits.iter().map(|h| h.memory.id.clone()).collect();
            let _ = c.store.touch_used(&ids, crate::now_ms());
            log(super::loggable(q), hits.len());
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
            let asked = audience::person_asks(rt, thread_id, Ask::Remember);
            if !cfg.extract && !asked {
                return Err("The user turned off \"Learn from chats\" in Memory: save something only when they ask you to remember it.".into());
            }
            let text = arg(args, "text").ok_or("memory_remember needs a text.")?;
            let kind = arg(args, "kind")
                .and_then(Kind::parse)
                .unwrap_or(Kind::Semantic);
            let replaced = match arg(args, "replaces") {
                Some(id) => Some(
                    c.store
                        .get(id)
                        .ok()
                        .filter(|m| scopes.contains(&m.scope))
                        .ok_or("replaces: no memory with this id is visible from this thread.")?,
                ),
                None => None,
            };
            let subject = arg(args, "subject")
                .or(replaced.as_ref().map(|m| m.subject.as_str()))
                .filter(|s| !fondation_memory::text::normalize_subject(s).is_empty())
                .ok_or(
                    "memory_remember needs a subject: two to four words naming what the memory is about (\"test command\"), so that a later correction replaces it.",
                )?;
            let scope = match (arg(args, "scope"), &replaced) {
                (None, Some(old)) => old.scope.clone(),
                (Some("user"), _) => Scope::User.key(),
                (Some("thread"), _) => Scope::Thread(thread_id.into()).key(),
                (Some("agent"), _) => {
                    let agent = agent_of(rt, thread_id);
                    Scope::Agent(agent.ok_or("This thread is not a bot's: no agent scope.")?).key()
                }
                _ => project.map_or(Scope::User, Scope::Project).key(),
            };
            let mut m = NewMemory::new(scope, kind, text)
                .subject(subject)
                .source(thread_id)
                .confidence(0.7);
            m.replaces = replaced.map(|old| old.id);
            // Owner decision 2: active at once only when the person asked for it in this turn.
            if !asked {
                m.status = Status::Pending;
            }
            let mut out = c.write(m)?;
            log(&format!("{} ({})", out.memory.id, out.memory.scope), 1);
            let similar = match out.memory.status {
                Status::Rejected => Vec::new(),
                _ => c.similar(&out.memory, &scopes),
            };
            // Close to one the person wrote, which it may contradict: the person decides.
            if out.memory.status == Status::Active
                && !out.duplicate
                && out.superseded.is_none()
                && similar.iter().any(Memory::written_by_user)
            {
                out.memory = c
                    .store
                    .hold(&out.memory.id, crate::now_ms())
                    .map_err(|e| e.to_string())?;
            }
            // With reading off, the answer shows no other memory either.
            let shown: &[Memory] = if cfg.inject { &similar } else { &[] };
            Ok(remembered(&out, shown))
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
            // What is active, the person approved or asked for.
            let own_proposal = m.status == Status::Pending && m.source == thread_id;
            if !own_proposal && !audience::person_asks(rt, thread_id, Ask::Forget) {
                return Err("The user approved this memory: only they decide to drop it. If it is outdated, call memory_remember with the new fact and this id in replaces, and the user reviews it.".into());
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
