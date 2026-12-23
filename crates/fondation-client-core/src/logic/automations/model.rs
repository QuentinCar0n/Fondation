//! What `/api/automations` answers (`AutomationModels.swift`).

use serde::Deserialize;
use serde_json::{Value, json};

use super::format::{cost, tries_text};
use crate::logic::clock::LocalClock;
use crate::logic::plan::counted;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AutomationTemplate {
    pub id: String,
    pub name: String,
    pub summary: String,
    /// "GitHub · schedule · PDF".
    pub meta: String,
    pub glyph: String,
    /// Two colors, `#1e3a8a`.
    pub tint: Vec<String>,
    /// False: announced, cannot be created yet.
    pub available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AutomationScope {
    All,
    Projects { project_ids: Vec<String> },
}

impl<'de> Deserialize<'de> for AutomationScope {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        if !v.is_object() {
            return Err(serde::de::Error::custom("a scope is an object"));
        }
        if v["kind"] != "projects" {
            return Ok(Self::All);
        }
        let ids = serde_json::from_value(v["project_ids"].clone());
        Ok(Self::Projects {
            project_ids: ids.unwrap_or_default(),
        })
    }
}

impl AutomationScope {
    pub(super) fn json(&self) -> Value {
        match self {
            Self::All => json!({ "kind": "all" }),
            Self::Projects { project_ids } => {
                json!({ "kind": "projects", "project_ids": project_ids })
            }
        }
    }
}

/// The window an automation works in.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct AutomationTrigger {
    /// "01:00".
    pub time_of_day: String,
    pub end_time: String,
    /// 0 is Sunday, 6 is Saturday.
    pub weekdays: Vec<i64>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct AutomationSettings {
    /// The GitHub label of the issues it takes.
    pub label: String,
    /// Dollars per night.
    pub budget_usd: f64,
    pub provider: Option<String>,
    pub model: Option<String>,
    pub max_tries: i64,
    pub draft_pr: bool,
    pub issue_timeout_minutes: i64,
}

/// One night.
#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct AutomationRun {
    pub id: String,
    pub automation_id: String,
    pub started_at: i64,
    pub ended_at: Option<i64>,
    pub status: String,
    pub stop_reason: Option<String>,
    pub manual: bool,
    pub spent_usd: f64,
    pub digest_seen: bool,
    /// "Queue empty", "Window ended".
    #[serde(skip)]
    pub stop_label: String,
}

impl AutomationRun {
    fn fill(&mut self) {
        self.stop_label = match self.stop_reason.as_deref() {
            Some("queue_empty") => "Queue empty".into(),
            Some("window_end") => "Window ended".into(),
            Some("budget") => "Budget reached".into(),
            Some("stopped") => "Stopped".into(),
            Some("disabled") => "Turned off".into(),
            Some("interrupted") => "Interrupted by a restart".into(),
            Some("limit") => "Run-now limit".into(),
            Some(other) => titled(&other.replace('_', " ")),
            None if self.status == "running" => "Running".into(),
            None => super::format::NONE.into(),
        };
    }
}

/// Every word with a capital, the rest in lower case.
fn titled(s: &str) -> String {
    let word = |w: &str| {
        let mut c = w.chars();
        c.next().map_or(String::new(), |first| {
            format!("{}{}", first.to_uppercase(), c.as_str().to_lowercase())
        })
    };
    s.split(' ').map(word).collect::<Vec<_>>().join(" ")
}

fn queued() -> String {
    "queued".into()
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AutomationQueueItem {
    pub automation_id: String,
    pub project_id: String,
    pub project_name: String,
    /// Of the issue.
    pub number: i64,
    pub title: String,
    pub url: String,
    pub position: i64,
    #[serde(default = "queued")]
    pub state: String,
    pub attempts: i64,
    pub added_at: i64,
    /// `<project_id>:<number>`, for the calls of the queue.
    #[serde(skip)]
    pub key: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AutomationTests {
    pub command: Option<String>,
    pub passed: Option<i64>,
    pub failed: Option<i64>,
    pub total: Option<i64>,
    pub notes: Option<String>,
}

/// What the agent says of its work on an issue.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AutomationFixSummary {
    pub status: Option<String>,
    pub cause: Option<String>,
    pub tests: Option<AutomationTests>,
    pub risk: Option<String>,
    pub blocked_reason: Option<String>,
    pub pr_title: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Enum)]
pub enum AutomationItemStatus {
    Queued,
    Running,
    Fixed,
    Failed,
    Blocked,
    Skipped,
    #[default]
    Unknown,
}

/// An issue a night worked on.
#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct AutomationRunItem {
    pub id: String,
    pub run_id: String,
    pub automation_id: String,
    pub project_id: String,
    pub project_name: String,
    pub number: i64,
    pub title: String,
    pub url: String,
    /// As the machine wrote it.
    pub status: String,
    pub tries: i64,
    pub started_at: Option<i64>,
    pub ended_at: Option<i64>,
    pub duration_ms: Option<i64>,
    pub cost_usd: f64,
    /// `provider`, or `estimate`.
    pub cost_source: String,
    pub branch: Option<String>,
    pub pr_url: Option<String>,
    pub report_path: Option<String>,
    pub thread_id: Option<String>,
    pub summary: Option<AutomationFixSummary>,
    pub log: String,
    pub reviewed: bool,
    #[serde(skip)]
    pub outcome: AutomationItemStatus,
    /// "Fixed · tests 312/312 · 1 try · $1.25", or why it stopped.
    #[serde(skip)]
    pub review_line: String,
    #[serde(skip)]
    pub has_report: bool,
    /// Its report is a PDF; else a page.
    #[serde(skip)]
    pub has_pdf: bool,
}

impl AutomationRunItem {
    fn fill(&mut self) {
        use AutomationItemStatus::*;
        self.outcome = match self.status.as_str() {
            "queued" => Queued,
            "running" => Running,
            "fixed" => Fixed,
            "failed" => Failed,
            "blocked" => Blocked,
            "skipped" => Skipped,
            _ => Unknown,
        };
        let tries = tries_text(self.tries);
        self.review_line = match self.outcome {
            Fixed => {
                let tests = self.summary.as_ref().and_then(|s| s.tests.as_ref());
                let tests = tests.and_then(|t| Some((t.passed.unwrap_or(0), t.total?)));
                let tests = tests.filter(|(_, total)| *total > 0);
                let tests = tests.map(|(passed, total)| format!("tests {passed}/{total} · "));
                let tests = tests.unwrap_or_default();
                format!("Fixed · {tests}{tries} · {}", cost(self.cost_usd))
            }
            Blocked => {
                let why = self
                    .summary
                    .as_ref()
                    .and_then(|s| s.blocked_reason.as_deref());
                let why = why.filter(|w| !w.is_empty()).unwrap_or("needs you");
                format!("Blocked · {why}")
            }
            Failed => {
                let last = self.log.split('\n').rfind(|l| !l.is_empty());
                format!("Gave up after {tries} · {}", last.unwrap_or("gave up"))
            }
            _ => titled(&self.status),
        };
        self.has_report = self.report_path.is_some();
        self.has_pdf = self
            .report_path
            .as_ref()
            .is_some_and(|p| p.ends_with(".pdf"));
    }
}

/// How a night ended.
#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct AutomationDigest {
    pub run_id: String,
    pub automation_id: String,
    pub automation_name: String,
    pub fixed: i64,
    pub failed: i64,
    pub blocked: i64,
    pub skipped: i64,
    pub spent_usd: f64,
    pub stop_reason: Option<String>,
    /// "Nightly issue fixer: night finished".
    #[serde(skip)]
    pub title: String,
    /// "2 fixed · 0 failed · 1 blocked · $3.40".
    #[serde(skip)]
    pub body: String,
}

impl AutomationDigest {
    fn fill(&mut self) {
        self.title = format!("{}: night finished", self.automation_name);
        self.body = format!(
            "{} fixed · {} failed · {} blocked · {}",
            self.fixed,
            self.failed,
            self.blocked,
            cost(self.spent_usd)
        );
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct Automation {
    pub id: String,
    pub template: String,
    pub name: String,
    pub enabled: bool,
    pub scope: AutomationScope,
    pub trigger: AutomationTrigger,
    pub settings: AutomationSettings,
    pub created_at: i64,
    pub updated_at: i64,
    pub glyph: String,
    pub tint: Vec<String>,
    pub queued: i64,
    pub needs_review: i64,
    pub next_run_at: Option<i64>,
    pub window_open: bool,
    pub running: bool,
    pub active_run_id: Option<String>,
    pub last_run: Option<AutomationRun>,
    /// Shown once; then `AutomationCall::MarkSeen`.
    pub unseen_digest: Option<AutomationDigest>,
    /// "All projects", "2 projects".
    #[serde(skip)]
    pub scope_line: String,
}

impl Automation {
    pub(super) fn fill(&mut self) {
        self.scope_line = match &self.scope {
            AutomationScope::All => "All projects".into(),
            AutomationScope::Projects { project_ids } => {
                counted(project_ids.len(), "project", "projects")
            }
        };
        self.last_run.iter_mut().for_each(AutomationRun::fill);
        self.unseen_digest
            .iter_mut()
            .for_each(AutomationDigest::fill);
    }
}

/// "Tonight 01:00 · 3 queued".
#[uniffi::export]
pub fn automation_night_pill(automation: Automation, clock: LocalClock) -> String {
    let a = automation;
    // Written with 24 hours everywhere.
    let clock = LocalClock {
        hour24: true,
        ..clock
    };
    let queued = format!("{} queued", a.queued);
    let when = match a.next_run_at {
        _ if !a.enabled => "Off".into(),
        _ if a.running => "Running now".into(),
        None => return queued,
        Some(_) if a.window_open => "Window open".into(),
        Some(at) => {
            let soon = at - clock.now_ms < 18 * 3_600_000 || clock.day(at) == clock.today();
            let day = if soon { "Tonight" } else { clock.weekday(at) };
            format!("{day} {}", clock.time(at))
        }
    };
    format!("{when} · {queued}")
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct AutomationStats {
    pub fixed_this_week: i64,
    /// 0 to 1.
    pub success_rate: Option<f64>,
    pub avg_minutes: Option<f64>,
    pub cost_last_night: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct AutomationProject {
    pub id: String,
    pub name: String,
    pub repo: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct AutomationDetail {
    pub automation: Automation,
    pub queue: Vec<AutomationQueueItem>,
    /// What waits for a look.
    pub review: Vec<AutomationRunItem>,
    pub last_run: Option<AutomationRun>,
    pub last_run_items: Vec<AutomationRunItem>,
    pub stats: AutomationStats,
    pub projects: Vec<AutomationProject>,
    /// Every automation of the machine is stopped.
    pub stopped: bool,
}

impl AutomationDetail {
    pub(super) fn read(json: &str) -> Option<Self> {
        let mut d: Self = serde_json::from_str(json).ok()?;
        d.automation.fill();
        d.last_run.iter_mut().for_each(AutomationRun::fill);
        for q in &mut d.queue {
            q.key = format!("{}:{}", q.project_id, q.number);
        }
        let items = d.review.iter_mut().chain(&mut d.last_run_items);
        items.for_each(AutomationRunItem::fill);
        Some(d)
    }
}

/// A night in the list of the runs.
#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct AutomationRunRow {
    pub run: AutomationRun,
    pub digest: AutomationDigest,
}

pub(super) fn read_automation(json: &str) -> Option<Automation> {
    let mut a: Automation = serde_json::from_str(json).ok()?;
    a.fill();
    Some(a)
}

pub(super) fn read_runs(json: &str) -> Option<Vec<AutomationRunRow>> {
    #[derive(Deserialize)]
    struct Runs {
        runs: Vec<AutomationRunRow>,
    }
    let mut rows = serde_json::from_str::<Runs>(json).ok()?.runs;
    for r in &mut rows {
        r.run.fill();
        r.digest.fill();
    }
    Some(rows)
}

pub(super) fn read_items(json: &str) -> Option<Vec<AutomationRunItem>> {
    let mut items: Vec<AutomationRunItem> = serde_json::from_str(json).ok()?;
    items.iter_mut().for_each(AutomationRunItem::fill);
    Some(items)
}

/// The issues of one night: the answer of `AutomationCall::RunItems`. Empty when it cannot be read.
#[uniffi::export]
pub fn automation_run_items(json: String) -> Vec<AutomationRunItem> {
    let v: Value = serde_json::from_str(&json).unwrap_or_default();
    read_items(&v["items"].to_string()).unwrap_or_default()
}
