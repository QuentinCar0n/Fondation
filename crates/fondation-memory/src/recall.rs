//! Hybrid recall: FTS5 ranks and vector ranks fused by reciprocal rank fusion, only live active
//! memories of the allowed scopes; the scope order (thread, project, agent, user) breaks ties.

use std::collections::HashMap;

use serde::Serialize;

use crate::embed::Embedder;
use crate::{Memory, MemoryStore, Result, Scope, Status};

/// RRF constant (the usual 60).
const RRF_K: f32 = 60.0;
/// Below this cosine similarity a vector match alone is noise (e5 scores unrelated texts
/// around 0.78 to 0.81).
pub const MIN_SIMILARITY: f32 = 0.82;

#[derive(Debug, Clone)]
pub struct RecallQuery {
    pub text: String,
    /// Scopes the caller may read (`user`, `project:<id>`, ...).
    pub scopes: Vec<String>,
    pub limit: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecallHit {
    pub memory: Memory,
    pub score: f32,
    /// How it was found: `keyword`, `vector` or `both`.
    pub matched: &'static str,
}

/// Scopes a turn may read: the user's, its project's, its agent's and its own thread's.
pub fn scopes_for(
    project_id: Option<&str>,
    agent_id: Option<&str>,
    thread_id: &str,
) -> Vec<String> {
    let mut v = vec![Scope::Thread(thread_id.into()).key()];
    if let Some(p) = project_id.filter(|p| !p.is_empty()) {
        v.push(Scope::Project(p.into()).key());
    }
    if let Some(a) = agent_id.filter(|a| !a.is_empty()) {
        v.push(Scope::Agent(a.into()).key());
    }
    v.push(Scope::User.key());
    v
}

pub fn recall(
    store: &MemoryStore,
    embedder: Option<&Embedder>,
    q: &RecallQuery,
) -> Result<Vec<RecallHit>> {
    let limit = q.limit.clamp(1, 50);
    let mut scores: HashMap<String, (f32, bool, bool)> = HashMap::new();
    for (rank, id) in store
        .keyword(&q.text, &q.scopes, limit * 3)?
        .into_iter()
        .enumerate()
    {
        let e = scores.entry(id).or_insert((0.0, false, false));
        e.0 += 1.0 / (RRF_K + rank as f32 + 1.0);
        e.1 = true;
    }
    if let Some(vector) = embedder.and_then(|e| e.query(&q.text)) {
        for (rank, (id, distance)) in store.nearest(&vector, limit * 6)?.into_iter().enumerate() {
            if 1.0 - distance < MIN_SIMILARITY {
                break;
            }
            let e = scores.entry(id).or_insert((0.0, false, false));
            e.0 += 1.0 / (RRF_K + rank as f32 + 1.0);
            e.2 = true;
        }
    }
    let mut hits = Vec::new();
    for (id, (score, kw, vec)) in scores {
        let Ok(m) = store.get(&id) else { continue };
        // The vector index holds every status: keep live active memories of allowed scopes.
        if m.status != Status::Active
            || !m.is_live()
            || m.hidden_at.is_some()
            || !q.scopes.contains(&m.scope)
        {
            continue;
        }
        let tie = Scope::parse(&m.scope).map_or(0.0, |s| (3 - s.rank()) as f32 * 1e-4);
        hits.push(RecallHit {
            memory: m,
            score: score + tie,
            matched: match (kw, vec) {
                (true, true) => "both",
                (true, false) => "keyword",
                _ => "vector",
            },
        });
    }
    hits.sort_by(|a, b| b.score.total_cmp(&a.score));
    hits.truncate(limit);
    Ok(hits)
}
