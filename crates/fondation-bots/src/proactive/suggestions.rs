//! Memory suggestions (`memory_suggest`): `proactive/suggestions.json` (SPEC 13.5).

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use super::files::{self, LOCK};
use crate::paths::BotPaths;

pub const MAX_PENDING: usize = 50;
pub const MAX_TEXT_CHARS: usize = 1000;
/// Answered suggestions are kept this long (the bot does not suggest them again).
pub const ANSWERED_KEEP_MS: i64 = 30 * 24 * 3600 * 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SuggestionStatus {
    Pending,
    Accepted,
    Dismissed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemorySuggestion {
    pub id: String,
    pub text: String,
    #[serde(default)]
    pub reason: String,
    pub status: SuggestionStatus,
    pub created_at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answered_at: Option<i64>,
}

fn path(paths: &BotPaths, bot_id: &str) -> PathBuf {
    files::dir(paths, bot_id).join("suggestions.json")
}

pub fn all(paths: &BotPaths, bot_id: &str) -> Vec<MemorySuggestion> {
    files::read(&path(paths, bot_id))
}

pub fn pending(paths: &BotPaths, bot_id: &str) -> Vec<MemorySuggestion> {
    all(paths, bot_id)
        .into_iter()
        .filter(|s| s.status == SuggestionStatus::Pending)
        .collect()
}

pub fn get(paths: &BotPaths, bot_id: &str, id: &str) -> Option<MemorySuggestion> {
    all(paths, bot_id).into_iter().find(|s| s.id == id)
}

/// Stores a pending suggestion. The same text (case and spaces ignored) already pending or
/// answered gives that suggestion back instead of a new one.
pub fn suggest(
    paths: &BotPaths,
    bot_id: &str,
    text: &str,
    reason: &str,
    now: i64,
) -> Result<MemorySuggestion, String> {
    let text = text.trim();
    if text.is_empty() {
        return Err("text is empty".into());
    }
    if text.chars().count() > MAX_TEXT_CHARS || reason.chars().count() > MAX_TEXT_CHARS {
        return Err(format!(
            "text and reason are limited to {MAX_TEXT_CHARS} characters"
        ));
    }
    let _g = LOCK.lock();
    let p = path(paths, bot_id);
    let mut v: Vec<MemorySuggestion> = files::read(&p);
    let norm = |s: &str| {
        s.split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase()
    };
    if let Some(same) = v.iter().find(|s| norm(&s.text) == norm(text)) {
        return Ok(same.clone());
    }
    if v.iter()
        .filter(|s| s.status == SuggestionStatus::Pending)
        .count()
        >= MAX_PENDING
    {
        return Err(format!(
            "{MAX_PENDING} suggestions already wait for the user"
        ));
    }
    v.retain(|s| s.answered_at.is_none_or(|a| now - a < ANSWERED_KEEP_MS));
    let s = MemorySuggestion {
        id: format!("sug_{}", uuid::Uuid::now_v7().simple()),
        text: text.to_string(),
        reason: reason.trim().to_string(),
        status: SuggestionStatus::Pending,
        created_at: now,
        answered_at: None,
    };
    v.push(s.clone());
    files::write(&p, &v).map_err(|e| {
        tracing::warn!(bot_id, error = %e, "bot_proactive_suggestions_write_failed");
        "Could not save the suggestion.".to_string()
    })?;
    Ok(s)
}

/// Marks a pending suggestion answered. `Ok(false)` when it is unknown or already answered.
pub fn answer(
    paths: &BotPaths,
    bot_id: &str,
    id: &str,
    status: SuggestionStatus,
    now: i64,
) -> Result<bool, String> {
    let _g = LOCK.lock();
    let p = path(paths, bot_id);
    let mut v: Vec<MemorySuggestion> = files::read(&p);
    let Some(s) = v
        .iter_mut()
        .find(|s| s.id == id && s.status == SuggestionStatus::Pending)
    else {
        return Ok(false);
    };
    s.status = status;
    s.answered_at = Some(now);
    files::write(&p, &v).map_err(|e| {
        tracing::warn!(bot_id, error = %e, "bot_proactive_suggestions_write_failed");
        "Could not save the suggestion.".to_string()
    })?;
    Ok(true)
}

/// MEMORY.md with `text` appended as a bullet line.
pub fn appended(memory: &str, text: &str) -> String {
    let mut out = memory.to_string();
    if !out.is_empty() && !out.ends_with('\n') {
        out.push('\n');
    }
    let line = text.trim().replace('\n', " ");
    out.push_str("- ");
    out.push_str(&line);
    out.push('\n');
    out
}
