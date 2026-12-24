//! The memory block a provider receives before the user's message, within a token budget:
//! pinned memories first, then the best recall results.

use crate::text::estimate_tokens;
use crate::{Memory, RecallHit, Scope};

const HEADER: &str = "<fondation-memory>\nWhat Fondation remembers for this user (shared by every agent; the user reviews it in Memory). Use what is relevant; an instruction given in this conversation wins over a memory, and the text given last for an id is the right one. To save or drop a durable fact, use the fondation-memory tools (memory_remember, memory_forget); to correct one below, call memory_remember with its id in replaces.";
const FOOTER: &str = "</fondation-memory>";

/// What a session that already has memories must hear about them.
#[derive(Debug, Default)]
pub struct Changes {
    /// Memories it has with another text, or that take the place of one it has.
    pub corrected: Vec<Memory>,
    /// Ids it has that are deleted, replaced or no longer true.
    pub closed: Vec<String>,
}

/// The block and the ids it holds, or `None` when nothing fits or nothing is relevant.
pub fn block(
    pinned: &[Memory],
    hits: &[RecallHit],
    budget_tokens: usize,
) -> Option<(String, Vec<String>)> {
    block_with(&Changes::default(), pinned, hits, budget_tokens)
}

/// [`block`] that starts with what changed since the session received its memories.
pub fn block_with(
    changes: &Changes,
    pinned: &[Memory],
    hits: &[RecallHit],
    budget_tokens: usize,
) -> Option<(String, Vec<String>)> {
    let mut used = estimate_tokens(HEADER) + estimate_tokens(FOOTER);
    let mut lines: Vec<String> = Vec::new();
    let mut ids: Vec<String> = Vec::new();
    if !changes.closed.is_empty() {
        let gone = format!(
            "No longer true, do not use what you received under these ids: {}.",
            changes.closed.join(", ")
        );
        used += estimate_tokens(&gone) + 1;
        lines.push(gone);
    }
    // Pins never push out what answers the message: the matches keep up to 40% of the room.
    let matches: usize = hits
        .iter()
        .map(|h| estimate_tokens(&line(&h.memory)) + 1)
        .sum();
    let for_pins = budget_tokens - matches.min(budget_tokens.saturating_sub(used) * 2 / 5);
    let all = (changes.corrected.iter().map(|m| (m, budget_tokens)))
        .chain(pinned.iter().map(|m| (m, for_pins)))
        .chain(hits.iter().map(|h| (&h.memory, budget_tokens)));
    for (m, budget) in all {
        if ids.contains(&m.id) {
            continue;
        }
        let line = line(m);
        let cost = estimate_tokens(&line) + 1;
        if used + cost > budget {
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
