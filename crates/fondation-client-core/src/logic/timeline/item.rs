//! A timeline item as the daemon sends it (`TurnItem`), read leniently: an item this version cannot
//! read is skipped, never the page.

use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::value::RawValue;

/// `kind.type`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Type {
    UserMessage,
    AssistantMessage,
    Reasoning,
    ProposedPlan,
    TodoList,
    CommandExecution,
    FileChange,
    FileSearch,
    WebSearch,
    DynamicTool,
    McpToolCall,
    Subagent,
    SubagentReport,
    ApprovalRequest,
    UserInputRequest,
    SecretRequest,
    BrowserIntervention,
    LinkRequest,
    HandoffRequest,
    FeedbackRequest,
    Checkpoint,
    Compaction,
    ContextCompaction,
    Handoff,
    Fork,
    ThreadCreated,
    CreatedThread,
    WorkflowOpening,
    RunInterruptRequest,
    RunInterruptResult,
    SystemNotice,
    Notification,
    Error,
    HtmlVisual,
    /// An item the daemon itself cannot read.
    Unknown,
    /// A kind newer than this version: nothing is drawn.
    #[default]
    #[serde(other)]
    Newer,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(crate) struct Todo {
    pub title: String,
    pub status: String,
}

/// An attachment as the daemon names it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize, uniffi::Record)]
pub struct TimelineAsset {
    pub hash_blake3: String,
    pub filename: String,
    pub mime: String,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(crate) struct Sender {
    pub attribution: String,
    pub label: Option<String>,
    pub thread_id: Option<String>,
    pub task_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(crate) struct WorkflowMember {
    pub title: String,
    pub status: String,
    pub progress: Option<String>,
    pub child_thread_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(crate) struct WorkflowPhase {
    pub title: String,
    #[serde(default)]
    pub members: Vec<WorkflowMember>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(crate) struct Workflow {
    pub title: String,
    pub description: Option<String>,
    pub agents: Option<String>,
    #[serde(default)]
    pub phases: Vec<WorkflowPhase>,
    #[serde(default)]
    pub unphased_members: Vec<WorkflowMember>,
    #[serde(default)]
    pub script: String,
}

/// The fields the rules read. The rest of the item stays in its JSON.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(default)]
pub(crate) struct Kind {
    #[serde(rename = "type")]
    pub ty: Type,
    pub text: Option<String>,
    pub streaming: Option<bool>,
    pub is_steer: Option<bool>,
    pub attachments: Option<Vec<TimelineAsset>>,
    pub command: Option<String>,
    pub command_id: Option<String>,
    pub exit_code: Option<i32>,
    pub duration_ms: Option<u64>,
    pub path: Option<String>,
    pub status: Option<String>,
    pub query: Option<String>,
    pub name: Option<String>,
    pub summary: Option<String>,
    pub title: Option<String>,
    pub markdown: Option<String>,
    pub approved: Option<bool>,
    pub items: Option<Vec<Todo>>,
    pub message: Option<String>,
    pub code: Option<String>,
    pub level: Option<String>,
    pub body: Option<String>,
    pub detail: Option<String>,
    pub request_id: Option<String>,
    pub decision: Option<Value>,
    pub answer: Option<String>,
    pub answers: Option<Value>,
    pub answered: Option<bool>,
    pub subagent_name: Option<String>,
    pub role: Option<String>,
    pub child_thread_id: Option<String>,
    pub started_at_ms: Option<i64>,
    pub ended_at_ms: Option<i64>,
    pub pending_request_kind: Option<String>,
    pub outcome: Option<String>,
    pub checkpoint_id: Option<String>,
    pub git_ref: Option<String>,
    pub added: Option<u32>,
    pub removed: Option<u32>,
    pub tokens_before: Option<u64>,
    pub tokens_after: Option<u64>,
    pub from_provider: Option<String>,
    pub to_provider: Option<String>,
    pub from_model: Option<String>,
    pub to_model: Option<String>,
    pub source_thread_id: Option<String>,
    pub target_thread_id: Option<String>,
    pub html: Option<String>,
    pub height_px: Option<u32>,
    pub url: Option<String>,
    pub hint: Option<String>,
    pub reason: Option<String>,
    pub target_env_id: Option<String>,
    pub environment_id: Option<String>,
    pub candidates: Option<Vec<super::machines::HandoffCandidate>>,
    pub provider_instance_id: Option<String>,
    pub reset_at_ms: Option<i64>,
    pub verification_url: Option<String>,
    pub server: Option<String>,
    pub app_html: Option<String>,
    pub sender: Option<Sender>,
    pub side_chat: Option<bool>,
    pub workflow: Option<Workflow>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub(crate) struct Item {
    pub id: String,
    pub thread_id: String,
    pub run_id: String,
    pub ordinal: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub kind: Kind,
    /// The JSON it was read from. The text of a streaming reply may be newer than it.
    #[serde(skip)]
    pub raw: String,
    /// Changes with each version of the item.
    #[serde(skip, default = "next_revision")]
    pub revision: u64,
}

pub(crate) fn next_revision() -> u64 {
    static LAST: AtomicU64 = AtomicU64::new(0);
    LAST.fetch_add(1, Ordering::Relaxed)
}

impl Item {
    pub fn read(raw: &str) -> Result<Self, serde_json::Error> {
        let mut item: Item = serde_json::from_str(raw)?;
        item.raw = raw.to_string();
        Ok(item)
    }

    pub fn is(&self, ty: Type) -> bool {
        self.kind.ty == ty
    }

    pub fn text(&self) -> &str {
        self.kind.text.as_deref().unwrap_or("")
    }

    /// `isMcpCard`: the sign-in card of a server, or the page of a tool. Outside the fold.
    pub fn is_mcp_card(&self) -> bool {
        let level = self.kind.level.as_deref();
        self.is(Type::SystemNotice) && level == Some("mcp_sign_in")
            || self.is(Type::DynamicTool) && self.kind.app_html.is_some()
    }

    /// The "New session" divider.
    pub fn is_fresh_session(&self) -> bool {
        self.is(Type::SystemNotice) && self.kind.level.as_deref() == Some("fresh_session")
    }

    /// Same account, another model.
    pub fn is_model_switch(&self) -> bool {
        let from = &self.kind.from_provider;
        self.is(Type::Handoff) && from.is_some() && *from == self.kind.to_provider
    }

    /// A message sent while the agent works.
    pub fn is_steer(&self) -> bool {
        self.kind.is_steer == Some(true)
    }

    pub fn is_streaming(&self) -> bool {
        self.kind.streaming == Some(true)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub(crate) struct RunState {
    pub kind: String,
    pub run_id: Option<String>,
    pub started_at_ms: Option<i64>,
    pub duration_ms: Option<u64>,
    pub code: Option<String>,
    pub message: Option<String>,
}

impl RunState {
    pub fn is_working(&self) -> bool {
        matches!(
            self.kind.as_str(),
            "starting" | "running" | "compacting" | "awaiting_checkpoint"
        )
    }

    pub fn is_awaiting_input(&self) -> bool {
        self.kind == "awaiting_input"
    }
}

/// What the rules read of a `ThreadSummary`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub(crate) struct Thread {
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub provider_instance_id: Option<String>,
    pub model_id: Option<String>,
    pub branch: Option<String>,
    pub worktree_path: Option<String>,
    pub run_state: RunState,
    pub pending_approvals: u32,
    pub pending_request_kind: Option<String>,
}

impl Thread {
    /// `TimelineDebug.workingRunId`.
    pub fn working_run(&self) -> Option<&str> {
        let run = &self.run_state;
        run.run_id.as_deref().filter(|_| run.is_working())
    }
}

/// `GET /api/threads/<id>`.
#[derive(Debug)]
pub(crate) struct Page {
    pub thread: Thread,
    pub items: Vec<Item>,
    pub has_earlier: bool,
    pub gap_before_ordinal: Option<u64>,
    pub total_items: u64,
    /// Items this version cannot read.
    pub skipped: u32,
}

impl Page {
    pub fn read(json: &str) -> Result<Self, serde_json::Error> {
        #[derive(Deserialize)]
        struct Wire<'a> {
            thread: Thread,
            #[serde(borrow, default)]
            items: Vec<&'a RawValue>,
            #[serde(default)]
            has_earlier: bool,
            gap_before_ordinal: Option<u64>,
            total_items: Option<u64>,
        }
        let wire: Wire = serde_json::from_str(json)?;
        let count = wire.items.len();
        let items: Vec<Item> = wire
            .items
            .into_iter()
            .filter_map(|raw| Item::read(raw.get()).ok())
            .collect();
        Ok(Self {
            thread: wire.thread,
            has_earlier: wire.has_earlier,
            gap_before_ordinal: wire.gap_before_ordinal,
            total_items: wire.total_items.unwrap_or(items.len() as u64),
            skipped: (count - items.len()) as u32,
            items,
        })
    }
}
