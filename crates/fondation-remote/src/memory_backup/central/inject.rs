//! Memory given to a turn (owner decision 4: on by default, 1500 tokens), the same way for
//! every provider family: a `<fondation-memory>` block before the prompt
//! (`TurnRequest::memory_context`), so Claude, Codex and ACP agents all receive it.
//!
//! Pinned memories and the best recall results for the user's message, minus what this
//! thread's session already received (the per-turn delta); a fresh, compacted or lost provider
//! session gets everything again. What the session received and that was corrected or deleted
//! since is told on its next turn. Every injected id is counted and written to the access log ("What agents
//! read").

use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Arc, OnceLock};

use fondation_memory::inject::{self, Changes};
use fondation_memory::{Memory, MemoryError, Status, recall};
use fondation_runtime::thread::no_project::NO_PROJECT_ID;
use parking_lot::Mutex;

use super::{Central, audience, shared};
use crate::FondationRuntime;

/// Recall results considered for one turn (the budget usually stops earlier).
const RECALL_LIMIT: usize = 12;

/// What one thread's current provider session received.
#[derive(Default)]
struct Given {
    /// Hash of the text by memory id.
    texts: HashMap<String, u64>,
    /// What the last turn added, with the hash each id had before it.
    last: Vec<(String, Option<u64>)>,
}

fn sent() -> &'static Mutex<HashMap<String, Given>> {
    static M: OnceLock<Mutex<HashMap<String, Given>>> = OnceLock::new();
    M.get_or_init(|| Mutex::new(HashMap::new()))
}

fn hash(text: &str) -> u64 {
    let mut h = DefaultHasher::new();
    text.hash(&mut h);
    h.finish()
}

/// The session no longer has what it received (compaction): the next turn gives it again.
pub fn session_lost(thread_id: &str) {
    sent().lock().remove(thread_id);
}

/// The turn ended before the provider got its message: it received nothing.
pub fn turn_not_started(thread_id: &str) {
    if let Some(g) = sent().lock().get_mut(thread_id) {
        for (id, before) in std::mem::take(&mut g.last) {
            match before {
                Some(h) => g.texts.insert(id, h),
                None => g.texts.remove(&id),
            };
        }
    }
}

/// The conversation a fresh session gets when the native one is refused while the turn runs,
/// after the memories the lost session had. Those of this turn are already in its prompt.
pub fn with_replay(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    text: &str,
    replay: Option<String>,
) -> Option<String> {
    if let Some(g) = sent().lock().get_mut(thread_id) {
        let turn: Vec<String> = g.last.iter().map(|(id, _)| id.clone()).collect();
        g.texts.retain(|id, _| turn.contains(id));
    }
    match (for_turn(rt, thread_id, text, false), replay) {
        (Some(m), Some(r)) => Some(format!("{m}\n\n{r}")),
        (m, r) => m.or(r),
    }
}

/// What changed in the memories this session has. `outside`: the turn answers somebody else, who
/// hears nothing of the person's own memories.
fn changes(c: &Central, given: &HashMap<String, u64>, scopes: &[String], outside: bool) -> Changes {
    let mut out = Changes::default();
    let usable =
        |m: &Memory| m.status == Status::Active && m.is_live() && scopes.contains(&m.scope);
    for (id, known) in given {
        let m = match c.store.get(id) {
            Ok(m) => m,
            Err(MemoryError::NotFound) => {
                out.closed.push(id.clone());
                continue;
            }
            Err(_) => continue,
        };
        if usable(&m) {
            if hash(&m.text) != *known {
                out.corrected.push(m);
            }
            continue;
        }
        if outside && !scopes.contains(&m.scope) {
            continue;
        }
        out.closed.push(id.clone());
        if let Some(next) = m.superseded_by.and_then(|id| c.store.get(&id).ok())
            && usable(&next)
            && !given.contains_key(&next.id)
        {
            out.corrected.push(next);
        }
    }
    out.closed.sort();
    out
}

/// The project of a thread and, for a bot home thread, its bot: the scopes a turn reads. A turn
/// that answers somebody else than the person never reads the person's own memories.
pub fn turn_scopes(rt: &Arc<FondationRuntime>, thread_id: &str) -> (Option<String>, Vec<String>) {
    let project = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|st| st.threads.get(thread_id).map(|t| t.project_id.clone()))
        // Chats without a project share a hidden one: their facts are the person's.
        .filter(|p| p != NO_PROJECT_ID);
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
        session_lost(thread_id);
    }
    // Claude Code runs a command only at the very start of a message.
    if text.trim_start().starts_with('/') {
        return None;
    }
    let c = shared(rt)?;
    let cfg = c.config();
    if !cfg.inject {
        return None;
    }
    let (_, scopes) = turn_scopes(rt, thread_id);
    let already = sent()
        .lock()
        .get(thread_id)
        .map(|g| g.texts.clone())
        .unwrap_or_default();
    let outside = !already.is_empty() && audience::is_outside_turn(rt, thread_id);
    let changes = changes(&c, &already, &scopes, outside);
    let pinned = c.store.pinned(&scopes).unwrap_or_default();
    let mut hits = c.recall(text, scopes, RECALL_LIMIT);
    let pinned: Vec<_> = pinned
        .into_iter()
        .filter(|m| !already.contains_key(&m.id))
        .collect();
    hits.retain(|h| !already.contains_key(&h.memory.id));
    let texts: HashMap<&str, u64> = changes
        .corrected
        .iter()
        .chain(&pinned)
        .chain(hits.iter().map(|h| &h.memory))
        .map(|m| (m.id.as_str(), hash(&m.text)))
        .collect();
    let block = inject::block_with(&changes, &pinned, &hits, cfg.budget_tokens);
    {
        let mut sent = sent().lock();
        let g = sent.entry(thread_id.to_string()).or_default();
        g.last.clear();
        if let Some((_, ids)) = &block {
            for id in &changes.closed {
                let before = g.texts.remove(id);
                g.last.push((id.clone(), before));
            }
            for id in ids {
                let before = g.texts.insert(id.clone(), texts[id.as_str()]);
                g.last.push((id.clone(), before));
            }
        }
    }
    let (block, ids) = block?;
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
