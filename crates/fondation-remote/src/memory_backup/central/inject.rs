//! Memory given to a turn (owner decision 4: on by default, 1500 tokens), the same way for
//! every provider family: a `<fondation-memory>` block before the prompt
//! (`TurnRequest::memory_context`), so Claude, Codex and ACP agents all receive it.
//!
//! Pinned memories and the best recall results for the user's message, minus what this
//! thread's session already received (the per-turn delta); a fresh provider session gets
//! everything again. Every injected id is counted and written to the access log ("What agents
//! read").

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, OnceLock};

use fondation_memory::{inject, recall};
use parking_lot::Mutex;

use super::{audience, shared};
use crate::FondationRuntime;

/// Recall results considered for one turn (the budget usually stops earlier).
const RECALL_LIMIT: usize = 12;

/// Ids already given to each thread's current provider session.
fn sent() -> &'static Mutex<HashMap<String, HashSet<String>>> {
    static M: OnceLock<Mutex<HashMap<String, HashSet<String>>>> = OnceLock::new();
    M.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The project of a thread and, for a bot home thread, its bot: the scopes a turn reads. A turn
/// that answers somebody else than the person never reads the person's own memories.
pub fn turn_scopes(rt: &Arc<FondationRuntime>, thread_id: &str) -> (Option<String>, Vec<String>) {
    let project = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|st| st.threads.get(thread_id).map(|t| t.project_id.clone()));
    let agent = agent_of(rt, thread_id);
    let mut scopes = recall::scopes_for(project.as_deref(), agent.as_deref(), thread_id);
    if audience::is_outside_turn(rt, thread_id) {
        scopes = audience::without_personal(scopes);
    }
    (project, scopes)
}

/// The bot whose home thread this is.
pub fn agent_of(rt: &Arc<FondationRuntime>, thread_id: &str) -> Option<String> {
    rt.bots()
        .and_then(|b| b.store.bot_by_home_thread(thread_id).ok().flatten())
        .map(|bot| bot.id)
}

/// The memory block of a turn, or `None` (injection off, nothing relevant, nothing new).
/// `fresh_session`: the provider starts a new session, which has seen no memory yet.
pub fn for_turn(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    text: &str,
    fresh_session: bool,
) -> Option<String> {
    if fresh_session {
        sent().lock().remove(thread_id);
    }
    let c = shared(rt)?;
    let cfg = c.config();
    if !cfg.inject {
        return None;
    }
    let (_, scopes) = turn_scopes(rt, thread_id);
    let pinned = c.store.pinned(&scopes).unwrap_or_default();
    let mut hits = c.recall(text, scopes, RECALL_LIMIT);
    let already = sent().lock().get(thread_id).cloned().unwrap_or_default();
    let pinned: Vec<_> = pinned
        .into_iter()
        .filter(|m| !already.contains(&m.id))
        .collect();
    hits.retain(|h| !already.contains(&h.memory.id));
    let (block, ids) = inject::block(&pinned, &hits, cfg.budget_tokens)?;
    sent()
        .lock()
        .entry(thread_id.to_string())
        .or_default()
        .extend(ids.iter().cloned());
    let _ = c.store.touch_used(&ids, crate::now_ms());
    super::super::global(rt).log_access(
        thread_id,
        "memory_injected",
        &format!("{} memories at the start of the turn", ids.len()),
        ids.len() as u32,
    );
    tracing::info!(memories = ids.len(), "memory_injected");
    Some(block)
}
