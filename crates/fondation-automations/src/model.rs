//! Automation model (docs/automations/SPEC.md section 3).

use serde::{Deserialize, Serialize};

/// Template an automation was made from. Only `NightlyIssueFixer` can be created in phase 1;
/// the others are listed in the gallery as "coming soon".
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AutomationTemplate {
    NightlyIssueFixer,
    CiFailureTriage,
    MorningPrDigest,
    WeeklyDepsUpdate,
    ReleaseNotes,
    Blank,
}

impl AutomationTemplate {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NightlyIssueFixer => "nightly_issue_fixer",
            Self::CiFailureTriage => "ci_failure_triage",
            Self::MorningPrDigest => "morning_pr_digest",
            Self::WeeklyDepsUpdate => "weekly_deps_update",
            Self::ReleaseNotes => "release_notes",
            Self::Blank => "blank",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        serde_json::from_value(serde_json::Value::String(s.to_string())).ok()
    }
}

/// Projects an automation looks at: every project added in Fondation, or a chosen subset.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Scope {
    #[default]
    All,
    Projects {
        project_ids: Vec<String>,
    },
}

impl Scope {
    pub fn includes(&self, project_id: &str) -> bool {
        match self {
            Self::All => true,
            Self::Projects { project_ids } => project_ids.iter().any(|p| p == project_id),
        }
    }
}

/// When a night starts and ends. Same field names as `schedule_options::ScheduleOptions`
/// (`timeOfDay`, `weekdays`): the daemon builds a `fixed_time` schedule from it and lets the
/// existing scheduler decide the start.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Trigger {
    /// "HH:MM", local time. Start of the window.
    pub time_of_day: String,
    /// "HH:MM", local time. End of the window (no new issue starts after it). May be earlier
    /// than `time_of_day`: the window then crosses midnight.
    pub end_time: String,
    /// 0 = Sunday ... 6 = Saturday: days a night may start on. Empty = every day.
    pub weekdays: Vec<u8>,
}

impl Default for Trigger {
    fn default() -> Self {
        Self {
            time_of_day: "01:00".into(),
            end_time: "06:00".into(),
            weekdays: vec![0, 1, 2, 3, 4, 5, 6],
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    /// Only open issues carrying this label are queued.
    pub label: String,
    /// Estimated spend per night after which no new issue starts.
    pub budget_usd: f64,
    /// Provider instance of the agent (`None`: the project's default provider).
    pub provider: Option<String>,
    pub model: Option<String>,
    /// Agent turns per issue before it is given up.
    pub max_tries: u32,
    /// Open the pull request as a draft (always true for the nightly fixer unless changed).
    pub draft_pr: bool,
    /// Wall-clock limit of one try; the turn is stopped after it.
    pub issue_timeout_minutes: u64,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            label: DEFAULT_LABEL.into(),
            budget_usd: DEFAULT_BUDGET_USD,
            provider: None,
            model: None,
            max_tries: DEFAULT_MAX_TRIES,
            draft_pr: true,
            issue_timeout_minutes: 90,
        }
    }
}

pub const DEFAULT_LABEL: &str = "fondation:auto";
pub const DEFAULT_BUDGET_USD: f64 = 10.0;
pub const DEFAULT_MAX_TRIES: u32 = 2;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Automation {
    pub id: String,
    pub template: AutomationTemplate,
    pub name: String,
    pub enabled: bool,
    pub scope: Scope,
    pub trigger: Trigger,
    pub settings: Settings,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueueState {
    Queued,
    Done,
    Removed,
}

impl QueueState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Queued => "queued",
            Self::Done => "done",
            Self::Removed => "removed",
        }
    }
    pub fn parse(s: &str) -> Self {
        match s {
            "done" => Self::Done,
            "removed" => Self::Removed,
            _ => Self::Queued,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct QueueItem {
    pub automation_id: String,
    pub project_id: String,
    pub project_name: String,
    pub number: u64,
    pub title: String,
    pub url: String,
    pub position: i64,
    pub state: QueueState,
    /// Tries already spent on this issue across nights (a restart gives back none).
    pub attempts: u32,
    pub added_at: i64,
}

impl QueueItem {
    pub fn key(&self) -> String {
        item_key(&self.project_id, self.number)
    }
}

/// `<project_id>:<number>`, the queue key used by the routes.
pub fn item_key(project_id: &str, number: u64) -> String {
    format!("{project_id}:{number}")
}

pub fn parse_item_key(key: &str) -> Option<(String, u64)> {
    let (p, n) = key.rsplit_once(':')?;
    if p.is_empty() {
        return None;
    }
    Some((p.to_string(), n.parse().ok()?))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RunStatus {
    Running,
    Done,
    Interrupted,
}

impl RunStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Done => "done",
            Self::Interrupted => "interrupted",
        }
    }
    pub fn parse(s: &str) -> Self {
        match s {
            "running" => Self::Running,
            "interrupted" => Self::Interrupted,
            _ => Self::Done,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StopReason {
    QueueEmpty,
    WindowEnd,
    Budget,
    Stopped,
    Disabled,
    Interrupted,
    Limit,
}

impl StopReason {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::QueueEmpty => "queue_empty",
            Self::WindowEnd => "window_end",
            Self::Budget => "budget",
            Self::Stopped => "stopped",
            Self::Disabled => "disabled",
            Self::Interrupted => "interrupted",
            Self::Limit => "limit",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        serde_json::from_value(serde_json::Value::String(s.to_string())).ok()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Run {
    pub id: String,
    pub automation_id: String,
    pub started_at: i64,
    pub ended_at: Option<i64>,
    pub status: RunStatus,
    pub stop_reason: Option<StopReason>,
    pub manual: bool,
    pub spent_usd: f64,
    pub digest_seen: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ItemStatus {
    Queued,
    Running,
    /// At work, and its agent waits for the user.
    Waiting,
    Fixed,
    Failed,
    Blocked,
    Skipped,
}

impl ItemStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Queued => "queued",
            Self::Running => "running",
            Self::Waiting => "waiting",
            Self::Fixed => "fixed",
            Self::Failed => "failed",
            Self::Blocked => "blocked",
            Self::Skipped => "skipped",
        }
    }
    pub fn parse(s: &str) -> Self {
        match s {
            "running" => Self::Running,
            "waiting" => Self::Waiting,
            "fixed" => Self::Fixed,
            "failed" => Self::Failed,
            "blocked" => Self::Blocked,
            "skipped" => Self::Skipped,
            _ => Self::Queued,
        }
    }
    /// Not ended yet.
    pub fn is_open(self) -> bool {
        matches!(self, Self::Running | Self::Waiting)
    }
    /// Needs the user's eyes in the morning.
    pub fn needs_review(self) -> bool {
        matches!(self, Self::Fixed | Self::Failed | Self::Blocked)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CostSource {
    /// Read from the provider's own usage data (tokens × model price).
    Provider,
    /// Estimated from the transcript length.
    Estimate,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RunItem {
    pub id: String,
    pub run_id: String,
    pub automation_id: String,
    pub project_id: String,
    pub project_name: String,
    pub number: u64,
    pub title: String,
    pub url: String,
    pub status: ItemStatus,
    pub tries: u32,
    pub started_at: Option<i64>,
    pub ended_at: Option<i64>,
    pub duration_ms: Option<i64>,
    pub cost_usd: f64,
    pub cost_source: CostSource,
    pub branch: Option<String>,
    pub pr_url: Option<String>,
    pub report_path: Option<String>,
    pub thread_id: Option<String>,
    pub summary: Option<crate::summary::FixSummary>,
    pub log: String,
    /// Dismissed from "Needs your review".
    pub reviewed: bool,
}

impl RunItem {
    pub fn key(&self) -> String {
        item_key(&self.project_id, self.number)
    }
}

/// End-of-night summary shown as "Needs your review" and sent as a notification.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct Digest {
    pub run_id: String,
    pub automation_id: String,
    pub automation_name: String,
    pub fixed: u32,
    pub failed: u32,
    pub blocked: u32,
    pub skipped: u32,
    pub spent_usd: f64,
    pub stop_reason: Option<StopReason>,
}

impl Digest {
    pub fn title(&self) -> String {
        format!("{}: night finished", self.automation_name)
    }
    pub fn body(&self) -> String {
        format!(
            "{} fixed · {} failed · {} blocked · ${:.2}",
            self.fixed, self.failed, self.blocked, self.spent_usd
        )
    }
}

pub fn new_id(prefix: &str) -> String {
    format!("{prefix}_{}", uuid::Uuid::now_v7().simple())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn item_keys_round_trip_with_colons_in_project_ids() {
        assert_eq!(
            parse_item_key(&item_key("prj:a", 12)),
            Some(("prj:a".into(), 12))
        );
        assert_eq!(parse_item_key("nope"), None);
        assert_eq!(parse_item_key(":3"), None);
    }

    #[test]
    fn defaults_follow_the_user_decisions() {
        let s = Settings::default();
        assert_eq!(s.label, "fondation:auto");
        assert_eq!(s.budget_usd, 10.0);
        assert_eq!(s.max_tries, 2);
        assert!(s.draft_pr);
        let t = Trigger::default();
        assert_eq!(
            (t.time_of_day.as_str(), t.end_time.as_str()),
            ("01:00", "06:00")
        );
    }

    #[test]
    fn scope_serializes_tagged() {
        let v = serde_json::to_value(Scope::Projects {
            project_ids: vec!["p1".into()],
        })
        .unwrap();
        assert_eq!(v["kind"], "projects");
        assert!(Scope::All.includes("x"));
    }
}
