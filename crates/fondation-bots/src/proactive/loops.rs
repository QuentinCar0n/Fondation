//! Open loops (follow-ups) of a bot: `proactive/loops.json` (SPEC 13.4).

use std::path::PathBuf;

use chrono::{NaiveDate, NaiveDateTime, NaiveTime};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::files::{self, LOCK};
use super::{local, local_ms, start_of_local_day};
use crate::paths::BotPaths;

pub const MAX_OPEN: usize = 200;
pub const MAX_TITLE_CHARS: usize = 200;
/// Done loops are forgotten after this long.
pub const DONE_KEEP_MS: i64 = 30 * 24 * 3600 * 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LoopStatus {
    Open,
    Done,
    Snoozed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenLoop {
    pub id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub due_at: Option<i64>,
    pub status: LoopStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snoozed_until: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_ref: Option<String>,
    pub created_at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub done_at: Option<i64>,
}

impl OpenLoop {
    /// The moment the loop asks for attention: the end of its snooze, else its due time.
    pub fn attention_at(&self) -> Option<i64> {
        match self.status {
            LoopStatus::Snoozed => self.snoozed_until,
            _ => self.due_at,
        }
    }
}

fn path(paths: &BotPaths, bot_id: &str) -> PathBuf {
    files::dir(paths, bot_id).join("loops.json")
}

/// A snoozed loop whose snooze ended is open again.
fn normalize(list: &mut [OpenLoop], now: i64) {
    for l in list {
        if l.status == LoopStatus::Snoozed && l.snoozed_until.is_none_or(|u| u <= now) {
            l.status = LoopStatus::Open;
            l.snoozed_until = None;
        }
    }
}

pub fn list(paths: &BotPaths, bot_id: &str, now: i64) -> Vec<OpenLoop> {
    let mut v: Vec<OpenLoop> = files::read(&path(paths, bot_id));
    normalize(&mut v, now);
    v
}

/// Open loops due before the end of the local day (or whose snooze ended).
pub fn due(paths: &BotPaths, bot_id: &str, now: i64) -> Vec<OpenLoop> {
    let end = start_of_local_day(now) + 24 * 3600 * 1000;
    list(paths, bot_id, now)
        .into_iter()
        .filter(|l| l.status == LoopStatus::Open && l.due_at.is_some_and(|d| d < end))
        .collect()
}

fn mutate<T>(
    paths: &BotPaths,
    bot_id: &str,
    now: i64,
    f: impl FnOnce(&mut Vec<OpenLoop>) -> Result<T, String>,
) -> Result<T, String> {
    let _g = LOCK.lock();
    let p = path(paths, bot_id);
    let mut v: Vec<OpenLoop> = files::read(&p);
    normalize(&mut v, now);
    let out = f(&mut v)?;
    v.retain(|l| l.status != LoopStatus::Done || l.done_at.is_none_or(|d| now - d < DONE_KEEP_MS));
    files::write(&p, &v).map_err(|e| {
        tracing::warn!(bot_id, error = %e, "bot_proactive_loops_write_failed");
        "Could not save the follow-ups.".to_string()
    })?;
    Ok(out)
}

pub fn add(
    paths: &BotPaths,
    bot_id: &str,
    title: &str,
    due_at: Option<i64>,
    source_ref: Option<String>,
    now: i64,
) -> Result<OpenLoop, String> {
    let title = title.trim();
    if title.is_empty() {
        return Err("title is empty".into());
    }
    if title.chars().count() > MAX_TITLE_CHARS {
        return Err(format!("title is limited to {MAX_TITLE_CHARS} characters"));
    }
    mutate(paths, bot_id, now, |v| {
        if v.iter().filter(|l| l.status != LoopStatus::Done).count() >= MAX_OPEN {
            return Err(format!("at most {MAX_OPEN} open follow-ups"));
        }
        let l = OpenLoop {
            id: format!("loop_{}", uuid::Uuid::now_v7().simple()),
            title: title.to_string(),
            due_at,
            status: LoopStatus::Open,
            snoozed_until: None,
            source_ref: source_ref.filter(|s| !s.trim().is_empty()),
            created_at: now,
            done_at: None,
        };
        v.push(l.clone());
        Ok(l)
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoopAction {
    Done,
    Snooze(i64),
    Reopen,
    Delete,
}

/// Applies `action` to loop `id`; `Ok(None)` after a delete, `Err` for an unknown id.
pub fn act(
    paths: &BotPaths,
    bot_id: &str,
    id: &str,
    action: LoopAction,
    now: i64,
) -> Result<Option<OpenLoop>, LoopError> {
    let res = mutate(paths, bot_id, now, |v| {
        let Some(i) = v.iter().position(|l| l.id == id) else {
            return Ok(Err(LoopError::NotFound));
        };
        if action == LoopAction::Delete {
            v.remove(i);
            return Ok(Ok(None));
        }
        let l = &mut v[i];
        match action {
            LoopAction::Done => {
                l.status = LoopStatus::Done;
                l.done_at = Some(now);
                l.snoozed_until = None;
            }
            LoopAction::Snooze(until) => {
                if until <= now {
                    return Ok(Err(LoopError::Invalid(
                        "snooze must end in the future".into(),
                    )));
                }
                l.status = LoopStatus::Snoozed;
                l.snoozed_until = Some(until);
                l.done_at = None;
            }
            LoopAction::Reopen => {
                l.status = LoopStatus::Open;
                l.snoozed_until = None;
                l.done_at = None;
            }
            LoopAction::Delete => {}
        }
        Ok(Ok(Some(l.clone())))
    });
    match res {
        Ok(r) => r,
        Err(e) => Err(LoopError::Io(e)),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoopError {
    NotFound,
    Invalid(String),
    Io(String),
}

/// Tomorrow at 09:00 local: the snooze without a duration.
pub fn default_snooze(now: i64) -> i64 {
    let d = local(now).date() + chrono::Duration::days(1);
    local_ms(d.and_time(NaiveTime::from_hms_opt(9, 0, 0).unwrap_or_default()))
}

/// A time given by the model or the app: milliseconds, RFC 3339, `YYYY-MM-DD HH:MM` or
/// `YYYY-MM-DDTHH:MM` (local), or `YYYY-MM-DD` (09:00 local).
pub fn parse_time(v: &Value) -> Option<i64> {
    if let Some(n) = v.as_i64() {
        return Some(n);
    }
    let s = v.as_str()?.trim();
    if let Ok(d) = chrono::DateTime::parse_from_rfc3339(s) {
        return Some(d.timestamp_millis());
    }
    for fmt in [
        "%Y-%m-%d %H:%M",
        "%Y-%m-%dT%H:%M",
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%d %H:%M:%S",
    ] {
        if let Ok(t) = NaiveDateTime::parse_from_str(s, fmt) {
            return Some(local_ms(t));
        }
    }
    NaiveDate::parse_from_str(s, "%Y-%m-%d")
        .ok()
        .map(|d| local_ms(d.and_time(NaiveTime::from_hms_opt(9, 0, 0).unwrap_or_default())))
}
