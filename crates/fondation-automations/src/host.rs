//! What the runner needs from the daemon, as traits (SPEC section 2.1). `fondation-remote`
//! implements them in `automations_glue.rs`; the tests use fakes. Every method may block (git,
//! gh, a PDF render): the runner calls them off the async runtime.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use chrono::NaiveDateTime;
use serde::{Deserialize, Serialize};

use crate::model::Digest;
use crate::store::FoundIssue;

/// What kind of UI a project has, for the agent's evidence hints.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ProjectKind {
    /// Xcode / SwiftPM app: simulator or Mac app screenshots.
    Apple,
    /// package.json with a web front end: headless browser screenshots.
    Web,
    #[default]
    Other,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProjectInfo {
    pub id: String,
    pub name: String,
    pub root: PathBuf,
    /// `owner/repo` when known (report header).
    pub repo: Option<String>,
    pub default_branch: Option<String>,
    pub kind: ProjectKind,
}

/// One issue of a list the daemon already fetched (the Issues tab refresh).
#[derive(Debug, Clone, PartialEq)]
pub struct ListedIssue {
    pub project_id: String,
    pub project_name: String,
    pub number: u64,
    pub title: String,
    pub url: String,
    pub labels: Vec<String>,
    pub open: bool,
}

pub trait IssueSource: Send + Sync {
    /// Every project added in Fondation that has a git repository.
    fn projects(&self) -> Vec<ProjectInfo>;
    /// Open issues of `project` carrying `label` (same `gh issue list` as the Issues tab).
    fn labeled_issues(&self, project: &ProjectInfo, label: &str)
    -> Result<Vec<FoundIssue>, String>;
}

/// What the runner asks the agent to do for one issue.
#[derive(Debug, Clone)]
pub struct FixRequest {
    pub automation_id: String,
    /// Id of the chat to make. The item already names it when the agent starts.
    pub thread_id: String,
    pub project: ProjectInfo,
    pub number: u64,
    pub title: String,
    pub url: String,
    pub thread_title: String,
    pub prompt: String,
    pub provider: Option<String>,
    pub model: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentHandle {
    pub thread_id: String,
    pub run_id: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum AgentPoll {
    Running,
    /// A card of the turn (an approval, a question, a secret) is open: only the user can answer.
    Waiting,
    /// The turn ended; the agent's last message.
    Done(String),
    Failed(String),
}

/// Usage of the whole fix thread so far.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct TurnUsage {
    /// From the daemon's token ledger: the provider's reported cost, or tokens × price.
    pub cost_usd: Option<f64>,
    /// Tokens from the ledger; characters / 4 of the transcript when the provider reported none.
    pub approx_tokens: u64,
}

pub trait AgentRunner: Send + Sync {
    /// New thread `req.thread_id` in a fresh worktree of the project, first turn sent.
    fn start(&self, req: &FixRequest) -> Result<AgentHandle, String>;
    /// Another turn in the same thread (second try).
    fn follow_up(&self, handle: &AgentHandle, prompt: &str) -> Result<AgentHandle, String>;
    fn poll(&self, handle: &AgentHandle) -> AgentPoll;
    fn cancel(&self, handle: &AgentHandle);
    /// The thread's worktree once created.
    fn worktree(&self, handle: &AgentHandle) -> Option<PathBuf>;
    fn usage(&self, handle: &AgentHandle) -> TurnUsage;
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct DiffInfo {
    pub files: Vec<String>,
    pub added: u64,
    pub removed: u64,
    /// `git diff --stat` text.
    pub stat: String,
    /// First lines of the unified diff, for the report.
    pub excerpt: String,
    /// Base branch the diff is taken against.
    pub base: String,
}

pub trait Workspace: Send + Sync {
    /// Commits what the agent left uncommitted in `worktree` with `message`, then measures the
    /// branch against its base (`base`, else the project's default branch).
    fn finalize(
        &self,
        worktree: &Path,
        base: Option<&str>,
        message: &str,
    ) -> Result<DiffInfo, String>;
}

#[derive(Debug, Clone)]
pub struct PrRequest {
    pub project: ProjectInfo,
    pub worktree: PathBuf,
    /// Remote branch to push to (`auto/<n>-<slug>`).
    pub head_branch: String,
    pub base: Option<String>,
    pub title: String,
    pub body: String,
    pub draft: bool,
}

/// The GitHub write side. There is deliberately no merge method.
pub trait GithubWriter: Send + Sync {
    /// Pushes the worktree's HEAD to `head_branch` and opens the pull request; its URL.
    fn open_pull_request(&self, req: &PrRequest) -> Result<String, String>;
    fn comment_issue(&self, project: &ProjectInfo, number: u64, body: &str) -> Result<(), String>;
}

pub trait Evidence: Send + Sync {
    /// Headless capture of a web page into `out` (PNG).
    fn capture_url(&self, url: &str, out: &Path) -> Result<(), String>;
    /// HTML file to PDF, locally. The method used ("swift helper", "chrome"...).
    fn render_pdf(&self, html: &Path, pdf: &Path) -> Result<String, String>;
}

pub trait Hooks: Send + Sync {
    fn notify(&self, digest: &Digest);
    /// Held while a night runs: keeps the Mac awake.
    fn keep_awake(&self) -> Option<Box<dyn Send>> {
        None
    }
}

pub trait Clock: Send + Sync {
    fn now_ms(&self) -> i64;
    fn now_local(&self) -> NaiveDateTime;
    /// Epoch milliseconds of a local wall-clock time.
    fn local_to_ms(&self, t: NaiveDateTime) -> i64;
}

pub struct SystemClock;

impl Clock for SystemClock {
    fn now_ms(&self) -> i64 {
        chrono::Utc::now().timestamp_millis()
    }
    fn now_local(&self) -> NaiveDateTime {
        chrono::Local::now().naive_local()
    }
    fn local_to_ms(&self, t: NaiveDateTime) -> i64 {
        use chrono::TimeZone;
        chrono::Local
            .from_local_datetime(&t)
            .earliest()
            .map(|d| d.timestamp_millis())
            .unwrap_or_else(|| t.and_utc().timestamp_millis())
    }
}

/// Everything the runner uses, cloned into each night.
#[derive(Clone)]
pub struct Deps {
    pub issues: Arc<dyn IssueSource>,
    pub agent: Arc<dyn AgentRunner>,
    pub workspace: Arc<dyn Workspace>,
    pub github: Arc<dyn GithubWriter>,
    pub evidence: Arc<dyn Evidence>,
    pub hooks: Arc<dyn Hooks>,
    pub clock: Arc<dyn Clock>,
    /// `<data>/automations`: reports and evidence.
    pub data_root: PathBuf,
    /// Between two polls of a running agent turn.
    pub poll_interval: Duration,
    /// Between two watcher passes from the tick.
    pub watch_interval: Duration,
}
