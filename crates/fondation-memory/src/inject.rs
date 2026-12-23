//! The memory block a provider receives before the user's message, within a token budget:
//! pinned memories first, then the best recall results.

use crate::text::estimate_tokens;
use crate::{Memory, RecallHit, Scope};

const HEADER: &str = "<fondation-memory>\nWhat Fondation remembers for this user (shared by every agent; the user reviews it in Memory). Use what is relevant; an instruction given in this conversation wins over a memory. To save or drop a durable fact, use the fondation-memory tools (memory_remember, memory_forget); to correct one below, call memory_remember with its id in replaces.";
const FOOTER: &str = "</fondation-memory>";

/// The block and the ids it holds, or `None` when nothing fits or nothing is relevant.
pub fn block(
    pinned: &[Memory],
    hits: &[RecallHit],
    budget_tokens: usize,
) -> Option<(String, Vec<String>)> {
    let mut used = estimate_tokens(HEADER) + estimate_tokens(FOOTER);
    let mut lines: Vec<String> = Vec::new();
    let mut ids: Vec<String> = Vec::new();
    let all = pinned.iter().chain(hits.iter().map(|h| &h.memory));
    for m in all {
        if ids.contains(&m.id) {
            continue;
        }
        let line = line(m);
        let cost = estimate_tokens(&line) + 1;
        if used + cost > budget_tokens {
            continue;
        }
        used += cost;
        ids.push(m.id.clone());
        lines.push(line);
    }
    if lines.is_empty() {
        return None;
    }
    Some((format!("{HEADER}\n{}\n{FOOTER}", lines.join("\n")), ids))
}

fn line(m: &Memory) -> String {
    let scope = match Scope::parse(&m.scope) {
        Some(Scope::User) => "user".to_string(),
        Some(Scope::Project(_)) => "project".to_string(),
        Some(Scope::Agent(a)) => format!("agent {a}"),
        Some(Scope::Thread(_)) => "this thread".to_string(),
        None => m.scope.clone(),
    };
    let date = chrono::DateTime::from_timestamp_millis(m.valid_from)
        .map(|d| d.format("%Y-%m-%d").to_string())
        .unwrap_or_default();
    let by = if m.written_by_user() {
        "the user"
    } else if m.source.starts_with("import:") {
        "an import"
    } else {
        "an agent"
    };
    format!(
        "- {} ({scope}, {}, from {by}, {date}, {})",
        m.text.replace('\n', " "),
        m.kind.as_str(),
        m.id
    )
}
