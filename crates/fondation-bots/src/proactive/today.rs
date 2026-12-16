//! `GET /api/bots/{id}/today` (SPEC 13.6): what needs the user, what the bot did today, what
//! comes next.

use rusqlite::params;
use serde::Serialize;

use super::files::{LogKind, LogOutcome, read_log};
use super::loops::{LoopStatus, OpenLoop};
use super::suggestions::MemorySuggestion;
use super::{
    Delivery, QuietHours, day_string, in_quiet_hours, local, next_briefing_at, next_heartbeat_at,
    settings, start_of_local_day, state,
};
use crate::BotsRuntime;
use crate::approvals::PendingCardInfo;
use crate::model::Bot;

/// Completed turns listed in `done`, at most.
const DONE_TURNS_MAX: usize = 20;
const TITLE_CHARS: usize = 90;

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum NeedsYou {
    Approval(PendingCardInfo),
    Memory(MemorySuggestion),
    Loop(OpenLoop),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DoneKind {
    Proactive,
    Briefing,
    Turn,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DoneItem {
    pub id: String,
    pub kind: DoneKind,
    pub at: i64,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    pub inbox_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delivered_via: Option<Delivery>,
    /// Inbox source of a completed turn (`app`, `schedule`, `telegram`...).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QuietChecks {
    pub count: usize,
    pub since: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpcomingSchedule {
    pub id: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_run_at: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Upcoming {
    pub next_check_at: Option<i64>,
    pub morning_briefing_at: Option<i64>,
    pub evening_briefing_at: Option<i64>,
    pub quiet_hours: Option<QuietHours>,
    pub schedules: Vec<UpcomingSchedule>,
    pub loops: Vec<OpenLoop>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProactiveSummary {
    pub enabled: bool,
    pub heartbeat_minutes: u32,
    pub quiet_now: bool,
    pub next_check_at: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TodayFeed {
    pub bot_id: String,
    pub generated_at: i64,
    pub proactive: ProactiveSummary,
    pub needs_you: Vec<NeedsYou>,
    pub done: Vec<DoneItem>,
    pub quiet_checks: QuietChecks,
    pub upcoming: Upcoming,
}

fn clip(s: &str, max: usize) -> String {
    let line = s
        .lines()
        .find(|l| !l.trim().is_empty())
        .unwrap_or("")
        .trim();
    if line.chars().count() <= max {
        return line.to_string();
    }
    let mut out: String = line.chars().take(max).collect();
    out.push('…');
    out
}

/// Turns finished today (other than heartbeats and briefings), newest first.
fn done_turns(rt: &BotsRuntime, bot_id: &str, since: i64) -> Vec<DoneItem> {
    let rows = rt.store.fondation().with_bot_tables(|tx| {
        let mut st = tx.prepare(
            "SELECT id, source, body, finished_at FROM bot_inbox WHERE bot_id = ?1 \
             AND state = 'done' AND finished_at >= ?2 \
             AND source NOT IN ('heartbeat', 'briefing') \
             ORDER BY finished_at DESC LIMIT ?3",
        )?;
        st.query_map(params![bot_id, since, DONE_TURNS_MAX as i64], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
            ))
        })?
        .collect::<Result<Vec<_>, _>>()
    });
    match rows {
        Ok(rows) => rows
            .into_iter()
            .map(|(id, source, body, at)| DoneItem {
                id: id.clone(),
                kind: DoneKind::Turn,
                at,
                title: clip(&body, TITLE_CHARS),
                text: None,
                inbox_id: id,
                delivered_via: None,
                source: Some(source),
            })
            .collect(),
        Err(e) => {
            tracing::warn!(bot_id, error = %e, "bot_proactive_done_turns_failed");
            Vec::new()
        }
    }
}

fn schedules(rt: &BotsRuntime, bot_id: &str) -> Vec<UpcomingSchedule> {
    let fs = rt.store.fondation();
    let Ok(tasks) = fs.list_scheduled_tasks() else {
        return Vec::new();
    };
    tasks
        .into_iter()
        .filter(|t| t.enabled)
        .filter(|t| {
            fs.get_kv(&format!("schedule.{}.options", t.id))
                .ok()
                .flatten()
                .as_ref()
                .and_then(crate::api::schedule_bot_id)
                == Some(bot_id)
        })
        .map(|t| UpcomingSchedule {
            next_run_at: (t.cron_expr.is_none() && t.interval_secs > 0)
                .then(|| t.last_run_at_ms.map(|l| l + t.interval_secs as i64 * 1000))
                .flatten(),
            id: t.id,
            title: t.title,
        })
        .collect()
}

pub fn feed(rt: &BotsRuntime, bot: &Bot, now: i64) -> TodayFeed {
    let s = settings(&rt.store, &bot.id);
    let st = state(&rt.store, &bot.id);
    let day_start = start_of_local_day(now);
    let day_end = day_start + 24 * 3600 * 1000;
    let today = day_string(local(now).date());

    let mut needs_you: Vec<NeedsYou> = rt
        .approvals
        .pending_for(&bot.id)
        .into_iter()
        .map(NeedsYou::Approval)
        .collect();
    needs_you.extend(
        super::suggestions::pending(&rt.paths, &bot.id)
            .into_iter()
            .map(NeedsYou::Memory),
    );
    let loops = super::loops::list(&rt.paths, &bot.id, now);
    let mut due: Vec<OpenLoop> = loops
        .iter()
        .filter(|l| l.status == LoopStatus::Open && l.due_at.is_some_and(|d| d < day_end))
        .cloned()
        .collect();
    due.sort_by_key(|l| l.due_at);
    needs_you.extend(due.into_iter().map(NeedsYou::Loop));

    let mut done = Vec::new();
    let mut quiet = QuietChecks {
        count: 0,
        since: None,
    };
    for e in read_log(&rt.paths, &bot.id)
        .into_iter()
        .filter(|e| e.at >= day_start)
    {
        match e.outcome {
            LogOutcome::Quiet => {
                quiet.count += 1;
                quiet.since = Some(quiet.since.map_or(e.at, |s| s.min(e.at)));
            }
            LogOutcome::Message => {
                let text = e.text.clone().unwrap_or_default();
                let (kind, title) = match e.kind {
                    LogKind::Briefing => (
                        DoneKind::Briefing,
                        if e.slot.as_deref() == Some("evening") {
                            "Evening briefing".to_string()
                        } else {
                            "Morning briefing".to_string()
                        },
                    ),
                    LogKind::Heartbeat => (DoneKind::Proactive, clip(&text, TITLE_CHARS)),
                };
                done.push(DoneItem {
                    id: e.id,
                    kind,
                    at: e.at,
                    title,
                    text: Some(text),
                    inbox_id: e.inbox_id,
                    delivered_via: Some(e.delivered_via),
                    source: None,
                });
            }
            LogOutcome::Failed => {}
        }
    }
    done.extend(done_turns(rt, &bot.id, day_start));
    done.sort_by_key(|d| std::cmp::Reverse(d.at));

    let mut later: Vec<OpenLoop> = loops
        .into_iter()
        .filter(|l| match l.status {
            LoopStatus::Done => false,
            LoopStatus::Snoozed => true,
            LoopStatus::Open => l.due_at.is_none_or(|d| d >= day_end),
        })
        .collect();
    later.sort_by_key(|l| (l.attention_at().is_none(), l.attention_at()));

    let next_check_at = next_heartbeat_at(&s, &st, now);
    let briefing = |slot: &super::BriefingSlot, last: &Option<String>| {
        if s.enabled {
            next_briefing_at(slot, last.as_deref() == Some(today.as_str()), now)
        } else {
            None
        }
    };
    TodayFeed {
        bot_id: bot.id.clone(),
        generated_at: now,
        proactive: ProactiveSummary {
            enabled: s.enabled,
            heartbeat_minutes: s.heartbeat_minutes,
            quiet_now: s.enabled && in_quiet_hours(&s.quiet_hours, local(now).time()),
            next_check_at,
        },
        needs_you,
        done,
        quiet_checks: quiet,
        upcoming: Upcoming {
            next_check_at,
            morning_briefing_at: briefing(&s.briefings.morning, &st.last_morning),
            evening_briefing_at: briefing(&s.briefings.evening, &st.last_evening),
            quiet_hours: (s.enabled && s.quiet_hours.enabled).then(|| s.quiet_hours.clone()),
            schedules: schedules(rt, &bot.id),
            loops: later,
        },
    }
}
