//! Limits of the subscriptions and activity of the agents, for a widget or a tray
//! (`FondationWidgetSnapshot.swift`, `FondationWidgetPresentation.swift`,
//! `MobileWidgetPublisher.swift`). The app keeps the last state in its data folder with
//! `keep_widget_snapshot`; the widget reads it with `read_widget_snapshot`.

use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::logic::composer::send::is_run_working;
use crate::logic::fields::Fields;
use crate::logic::misc::status::{FondationStatus, status_of_turn, status_view};
use crate::logic::{private_file, swift};

const FILE: &str = "widget-snapshot.json";
/// Limits are true for 15 minutes.
const USAGE_MS: i64 = 15 * 60_000;
/// An agent is no longer said to work after 10 minutes without news.
const AGENTS_MS: i64 = 10 * 60_000;

/// Never an email address in a widget.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct WidgetAccount {
    /// "Work", "QE" for an address, or "Account".
    pub name: String,
    pub remaining: Option<i32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct WidgetLimit {
    pub id: String,
    pub label: String,
    /// Percent.
    pub remaining: i32,
    pub resets_at: Option<i64>,
    pub accounts: Vec<WidgetAccount>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct WidgetProvider {
    pub name: String,
    pub driver: String,
    pub account_count: u32,
    pub windows: Vec<WidgetLimit>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct WidgetUsage {
    /// Unix ms of the oldest observation.
    pub checked_at: Option<i64>,
    pub providers: Vec<WidgetProvider>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum WidgetAgentsState {
    SignedOut,
    Unavailable,
    Loading,
    Snapshot,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct WidgetAgentRow {
    pub thread_id: String,
    pub title: String,
    /// `running`, `waiting_for_approval`, `waiting_for_input`, `failed`, `completed`.
    pub phase: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct WidgetAgents {
    pub state: WidgetAgentsState,
    pub environment: String,
    pub updated_at: i64,
    pub rows: Vec<WidgetAgentRow>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct WidgetSnapshot {
    pub usage: Option<WidgetUsage>,
    pub agents: Option<WidgetAgents>,
}

/// `false` when nothing changed or when it could not be written: do not draw the widgets again.
#[uniffi::export]
pub fn keep_widget_snapshot(data_dir: String, snapshot: WidgetSnapshot) -> bool {
    let file = Path::new(&data_dir).join(FILE);
    let Ok(text) = serde_json::to_string(&snapshot) else {
        return false;
    };
    if std::fs::read_to_string(&file).is_ok_and(|old| old == text) {
        return false;
    }
    private_file::write(&file, &text)
}

#[uniffi::export]
pub fn read_widget_snapshot(data_dir: String) -> Option<WidgetSnapshot> {
    let text = std::fs::read_to_string(Path::new(&data_dir).join(FILE)).ok()?;
    serde_json::from_str(&text).ok()
}

// MARK: from the machine

/// `GET /api/usage/limits`, at most every 5 minutes. `None`: keep the last one.
#[uniffi::export]
pub fn widget_usage(json: String) -> Option<WidgetUsage> {
    struct Window {
        id: String,
        label: String,
        remaining: i32,
        resets_at: Option<i64>,
    }
    struct Account {
        name: String,
        observed_at: i64,
        windows: Vec<Window>,
    }
    let o = swift::json_object(&json)?;
    let pools = Fields(&o).list("pools", |p| {
        let accounts = p.list("accounts", |a| {
            let windows = a.list("windows", |w| {
                Some(Window {
                    id: w.text("id")?,
                    label: w.text("label")?,
                    remaining: (100.0 - w.number("used_percent")?)
                        .round()
                        .clamp(0.0, 100.0) as i32,
                    resets_at: w.int("resets_at_ms"),
                })
            })?;
            Some(Account {
                name: account_name(&a.text("label")?, a.text("email")),
                observed_at: a.int("observed_at_ms")?,
                windows,
            })
        })?;
        Some((p.text("driver")?, p.text("label")?, accounts))
    })?;
    let checked_at = pools
        .iter()
        .flat_map(|(_, _, accounts)| accounts)
        .map(|a| a.observed_at)
        .min();
    let providers = pools
        .into_iter()
        .filter(|(driver, ..)| matches!(driver.as_str(), "claude" | "claudeAgent" | "codex"))
        .map(|(driver, name, accounts)| {
            let mut windows: Vec<WidgetLimit> = vec![];
            for a in &accounts {
                for w in &a.windows {
                    let at = windows.iter().position(|l| l.id == w.id);
                    let at = at.unwrap_or_else(|| {
                        windows.push(WidgetLimit {
                            id: w.id.clone(),
                            label: w.label.clone(),
                            remaining: 0,
                            resets_at: None,
                            accounts: vec![],
                        });
                        windows.len() - 1
                    });
                    let l = &mut windows[at];
                    l.resets_at = l.resets_at.into_iter().chain(w.resets_at).min();
                    l.accounts.push(WidgetAccount {
                        name: a.name.clone(),
                        remaining: Some(w.remaining),
                    });
                }
            }
            for l in &mut windows {
                let sum: i32 = l.accounts.iter().filter_map(|a| a.remaining).sum();
                l.remaining = (f64::from(sum) / l.accounts.len() as f64).round() as i32;
            }
            WidgetProvider {
                name,
                driver: if driver == "codex" {
                    driver
                } else {
                    "claudeAgent".into()
                },
                account_count: accounts.len() as u32,
                windows,
            }
        })
        .collect();
    Some(WidgetUsage {
        checked_at,
        providers,
    })
}

/// The label, else the initials of the two parts of the address.
pub(super) fn account_name(label: &str, email: Option<String>) -> String {
    if !label.is_empty() && !label.contains('@') {
        return label.into();
    }
    let mail = email.unwrap_or_else(|| label.into());
    let Some((name, domain)) = mail.split_once('@') else {
        return "Account".into();
    };
    let first = |s: &str| s.chars().next().map(String::from).unwrap_or_default();
    (first(name) + &first(domain)).to_uppercase()
}

/// A thread of the shell.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WidgetThread {
    pub id: String,
    pub title: String,
    pub is_side_chat: bool,
    /// `user_input`, or the kind of the approval that waits.
    pub pending_request_kind: Option<String>,
    pub pending_approvals: u32,
    /// `run_state.kind`.
    pub run_kind: String,
    pub updated_at_ms: i64,
}

/// The rows of the agents: those at work or that wait, and those that ended in the last ten
/// minutes. `threads`: the active ones; `None` when the machine did not answer.
/// `has_environment`: a machine is known.
#[uniffi::export]
pub fn widget_agents(
    threads: Option<Vec<WidgetThread>>,
    environment: String,
    has_environment: bool,
    now_ms: i64,
) -> WidgetAgents {
    let Some(threads) = threads else {
        return WidgetAgents {
            state: if has_environment {
                WidgetAgentsState::Unavailable
            } else {
                WidgetAgentsState::SignedOut
            },
            environment: if environment.is_empty() {
                "your environment".into()
            } else {
                environment
            },
            updated_at: now_ms,
            rows: vec![],
        };
    };
    let rows = threads
        .into_iter()
        .filter(|t| !t.is_side_chat)
        .filter_map(|t| {
            let recent = t.updated_at_ms >= now_ms - AGENTS_MS;
            let kind = t.pending_request_kind.as_deref();
            let phase = if kind == Some("user_input")
                || t.run_kind == "awaiting_input" && t.pending_approvals == 0
            {
                "waiting_for_input"
            } else if t.pending_approvals > 0 || kind.is_some() {
                "waiting_for_approval"
            } else if is_run_working(t.run_kind.clone()) {
                "running"
            } else if recent && t.run_kind == "failed" {
                "failed"
            } else if recent && t.run_kind == "completed" {
                "completed"
            } else {
                return None;
            };
            Some(WidgetAgentRow {
                thread_id: t.id,
                title: if t.title.is_empty() {
                    "Thread".into()
                } else {
                    t.title
                },
                phase: phase.into(),
            })
        })
        .collect();
    WidgetAgents {
        state: WidgetAgentsState::Snapshot,
        environment,
        updated_at: now_ms,
        rows,
    }
}

// MARK: what is drawn

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WidgetLimitView {
    pub label: String,
    pub remaining: i32,
    /// "5h · 40% left".
    pub text: String,
    /// Before `resets_at` and its time: "Next reset" or "Reset"; else the whole text, "Reset time
    /// unavailable".
    pub reset: String,
    pub resets_at_ms: Option<i64>,
    pub accounts: Vec<WidgetAccount>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WidgetProviderView {
    pub name: String,
    pub driver: String,
    /// "2 accounts · pooled", "Open Fondation to refresh".
    pub detail: String,
    /// The lowest first; empty when they are too old.
    pub limits: Vec<WidgetLimitView>,
    pub has_limits: bool,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WidgetUsageView {
    pub providers: Vec<WidgetProviderView>,
    pub fresh: bool,
    /// "3 more in Fondation".
    pub more: Option<String>,
    /// Draw again then: the limits are no longer true.
    pub expires_at_ms: Option<i64>,
    /// Without a provider: "No subscription limits available.".
    pub empty: Option<String>,
}

/// `max_limits`: how many fit for each provider.
#[uniffi::export]
pub fn widget_usage_view(usage: WidgetUsage, now_ms: i64, max_limits: u32) -> WidgetUsageView {
    let expires_at_ms = usage.checked_at.map(|checked| {
        let windows = usage.providers.iter().flat_map(|p| &p.windows);
        windows
            .filter_map(|w| w.resets_at)
            .filter(|at| *at > checked)
            .fold(checked + USAGE_MS, i64::min)
    });
    let fresh = expires_at_ms.is_some_and(|at| at > now_ms);
    let mut hidden = 0;
    let providers: Vec<_> = usage
        .providers
        .into_iter()
        .map(|p| {
            let has_limits = !p.windows.is_empty();
            let detail = match p.account_count {
                _ if !has_limits => "No limits available".into(),
                _ if !fresh => "Open Fondation to refresh".into(),
                n if n > 1 => format!("{n} accounts · pooled"),
                _ => "Subscription remaining".into(),
            };
            let mut windows = if fresh { p.windows } else { vec![] };
            windows.sort_by_key(|w| w.remaining);
            hidden += windows.len().saturating_sub(max_limits as usize);
            windows.truncate(max_limits as usize);
            WidgetProviderView {
                spoken: format!("{}. {detail}.", p.name),
                name: p.name,
                driver: p.driver,
                detail,
                limits: windows
                    .into_iter()
                    .map(|w| limit(w, usage.checked_at))
                    .collect(),
                has_limits,
            }
        })
        .collect();
    WidgetUsageView {
        fresh,
        more: (hidden > 0).then(|| format!("{hidden} more in Fondation")),
        expires_at_ms,
        empty: providers
            .is_empty()
            .then(|| "No subscription limits available.".into()),
        providers,
    }
}

fn limit(w: WidgetLimit, checked_at: Option<i64>) -> WidgetLimitView {
    WidgetLimitView {
        text: format!("{} · {}% left", w.label, w.remaining),
        reset: match w.resets_at {
            None => "Reset time unavailable",
            Some(at) if checked_at.is_some_and(|checked| at <= checked) => "Reset",
            Some(_) => "Next reset",
        }
        .into(),
        label: w.label,
        remaining: w.remaining,
        resets_at_ms: w.resets_at,
        accounts: w.accounts,
    }
}

/// "Claude, 5h, 40 percent remaining. Next reset 3:00 PM. Subscription remaining."
#[uniffi::export]
pub fn widget_limit_spoken(
    provider: String,
    limit: WidgetLimitView,
    reset_time: Option<String>,
    detail: String,
) -> String {
    let time = reset_time.map_or(String::new(), |t| format!(" {t}"));
    format!(
        "{provider}, {}, {} percent remaining. {}{time}. {detail}.",
        limit.label, limit.remaining, limit.reset
    )
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WidgetAgentView {
    pub thread_id: String,
    pub title: String,
    /// "Needs you", "Working", "Out of date".
    pub text: String,
    /// `None`: out of date.
    pub status: Option<FondationStatus>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WidgetAgentsView {
    /// Those that wait, then failed, at work, ended.
    pub rows: Vec<WidgetAgentView>,
    /// "2 need you", "1 active".
    pub summary: String,
    /// Without a row: "No active agents".
    pub empty: Option<String>,
    /// Draw again then: what still works is out of date.
    pub stale_at_ms: i64,
}

/// `None`: "Open Fondation to load agent activity".
#[uniffi::export]
pub fn widget_agents_view(agents: Option<WidgetAgents>, now_ms: i64) -> WidgetAgentsView {
    let Some(agents) = agents else {
        return WidgetAgentsView {
            rows: vec![],
            summary: String::new(),
            empty: Some("Open Fondation to load agent activity".into()),
            stale_at_ms: now_ms,
        };
    };
    let stale = now_ms - agents.updated_at >= AGENTS_MS;
    let mut rows: Vec<_> = agents
        .rows
        .into_iter()
        .map(|r| {
            let over = matches!(r.phase.as_str(), "completed" | "failed");
            let status = (over || !stale).then(|| status_of_turn(r.phase));
            WidgetAgentView {
                thread_id: r.thread_id,
                title: r.title,
                text: status.map_or("Out of date".into(), |s| status_view(s).label),
                status,
            }
        })
        .collect();
    rows.sort_by_key(|r| match r.status {
        Some(FondationStatus::NeedsYou) => 0,
        Some(FondationStatus::Failed) => 1,
        Some(FondationStatus::Working) => 2,
        _ => 3,
    });
    let count = |s| rows.iter().filter(|r| r.status == s).count();
    let (waiting, working) = (
        count(Some(FondationStatus::NeedsYou)),
        count(Some(FondationStatus::Working)),
    );
    WidgetAgentsView {
        summary: match (waiting, working) {
            (1, _) => "1 needs you".into(),
            (n @ 2.., _) => format!("{n} need you"),
            (_, n @ 1..) => format!("{n} active"),
            _ if rows.is_empty() => String::new(),
            _ if count(None) > 0 => "Out of date".into(),
            _ if count(Some(FondationStatus::Failed)) > 0 => "Failed".into(),
            _ => "Done".into(),
        },
        empty: rows.is_empty().then(|| match agents.state {
            WidgetAgentsState::SignedOut => "Sign in to Fondation to see agents".into(),
            WidgetAgentsState::Unavailable => format!("Couldn't reach {}", agents.environment),
            WidgetAgentsState::Loading => "Loading agents…".into(),
            WidgetAgentsState::Snapshot => "No active agents".into(),
        }),
        rows,
        stale_at_ms: agents.updated_at + AGENTS_MS,
    }
}
