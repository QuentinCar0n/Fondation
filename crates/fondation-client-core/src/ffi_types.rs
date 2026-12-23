use fondation_protocol::{
    EnvironmentDescriptor, Project, ShellSnapshot, ThreadSummary, TurnItemKind,
};
use serde::{Deserialize, Serialize};

use crate::item_details::ItemDetails;

// Every field after the first ones has a default, for the FFI constructors and for a view read
// from the offline cache of an older build.

/// The built-in project of the threads without one.
const NO_PROJECT_ID: &str = "prj_no_project";

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct ProjectView {
    pub id: String,
    pub name: String,
    pub root_path: String,
    /// The built-in project that holds the threads without a project: lists show its threads as
    /// chats, never the project.
    #[uniffi(default = false)]
    pub is_no_project: bool,
    #[uniffi(default = "")]
    pub monogram: String,
    #[uniffi(default = None)]
    pub default_branch: Option<String>,
    #[uniffi(default = "")]
    pub default_runtime_mode: String,
    #[uniffi(default = "")]
    pub default_provider_instance_id: String,
    #[uniffi(default = None)]
    pub default_model_id: Option<String>,
    #[uniffi(default = None)]
    pub setup_script: Option<String>,
    #[uniffi(default = false)]
    pub auto_pull: bool,
    #[uniffi(default = 0)]
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct ThreadView {
    pub id: String,
    pub project_id: Option<String>,
    pub title: String,
    /// State of the last run: "idle", "starting", "running", "awaiting_input", "compacting",
    /// "paused_usage_limit", "awaiting_checkpoint", "completed", "cancelled" or "failed".
    pub status: String,
    pub updated_at_ms: i64,
    #[uniffi(default = None)]
    pub parent_thread_id: Option<String>,
    #[uniffi(default = None)]
    pub link_origin: Option<String>,
    #[uniffi(default = None)]
    pub branch: Option<String>,
    #[uniffi(default = None)]
    pub worktree_path: Option<String>,
    #[uniffi(default = "")]
    pub provider_instance_id: String,
    #[uniffi(default = None)]
    pub model_id: Option<String>,
    /// See `SendOptions::runtime_mode`.
    #[uniffi(default = "")]
    pub runtime_mode: String,
    /// "default" or "plan".
    #[uniffi(default = "")]
    pub interaction_mode: String,
    #[uniffi(default = None)]
    pub run_id: Option<String>,
    /// Start of the run under way, for its timer.
    #[uniffi(default = None)]
    pub run_started_at_ms: Option<i64>,
    /// Length of a completed run.
    #[uniffi(default = None)]
    pub run_duration_ms: Option<u64>,
    /// Code and message of a failed run.
    #[uniffi(default = None)]
    pub run_error_code: Option<String>,
    #[uniffi(default = None)]
    pub run_error_message: Option<String>,
    /// The request a waiting run stopped at.
    #[uniffi(default = None)]
    pub run_request_id: Option<String>,
    /// A run stopped by a usage limit: when it is lifted, and whether the run then goes on alone.
    #[uniffi(default = None)]
    pub limit_reset_at_ms: Option<i64>,
    #[uniffi(default = None)]
    pub limit_auto_resume: Option<bool>,
    #[uniffi(default = None)]
    pub settled_at_ms: Option<i64>,
    #[uniffi(default = None)]
    pub snoozed_until_ms: Option<i64>,
    #[uniffi(default = false)]
    pub pinned: bool,
    #[uniffi(default = None)]
    pub group_name: Option<String>,
    #[uniffi(default = false)]
    pub is_side_chat: bool,
    #[uniffi(default = 0)]
    pub queued_turns: u32,
    /// Ranks given by hand in the Pinned and Active sections.
    #[uniffi(default = None)]
    pub pin_order: Option<i64>,
    #[uniffi(default = None)]
    pub active_order: Option<i64>,
    #[uniffi(default = None)]
    pub auto_settle_disabled_at_ms: Option<i64>,
    #[uniffi(default = None)]
    pub user_unsettled_at_ms: Option<i64>,
    #[uniffi(default = None)]
    pub archived_at_ms: Option<i64>,
    /// Grows with every event of the thread.
    #[uniffi(default = 0)]
    pub last_seq: u64,
    #[uniffi(default = 0)]
    pub pending_approvals: u32,
    /// What the thread waits for: "approval", "user_input", "secret", "feedback", "link" or
    /// "handoff".
    #[uniffi(default = None)]
    pub pending_request_kind: Option<String>,
    /// "normal" or "coordinator".
    #[uniffi(default = "normal")]
    pub mode: String,
    #[uniffi(default = 0)]
    pub diff_added: u32,
    #[uniffi(default = 0)]
    pub diff_removed: u32,
    /// Activity came after the last `mark_thread_visited` (never visited: any activity). The
    /// iPhone list shows it as "Done", for a completed thread only.
    #[serde(skip)]
    #[uniffi(default = false)]
    pub unread: bool,
    /// Marked by hand (`mark_thread_unread`) and not opened since: the dot of the Mac list.
    #[serde(skip)]
    #[uniffi(default = false)]
    pub marked_unread: bool,
}

/// An installed extension.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct ExtensionView {
    pub id: String,
    pub version: String,
    pub enabled: bool,
    /// Ships with the daemon.
    pub builtin: bool,
}

/// The machine and its daemon.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct EnvironmentView {
    pub environment_id: String,
    pub name: String,
    pub hostname: String,
    pub os: String,
    pub arch: String,
    pub always_on: bool,
    pub protocol_version: u32,
    pub min_protocol_version: u32,
    pub daemon_version: String,
    pub idle_rss_kb: u64,
    pub routes: Vec<String>,
    pub tailscale_ip: Option<String>,
    pub capabilities: Vec<String>,
    pub extensions: Vec<ExtensionView>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct ShellView {
    pub environment_name: String,
    pub projects: Vec<ProjectView>,
    /// Every active thread, the most recent first, also past the 1000 one shell carries.
    pub active_threads: Vec<ThreadView>,
    pub settled_count: u64,
    /// `None` only for a shell cached by an older build.
    #[uniffi(default = None)]
    pub environment: Option<EnvironmentView>,
    #[uniffi(default = 0)]
    pub cursor_seq: u64,
}

/// The wire name of a value that serializes as a string.
fn wire<T: Serialize>(v: &T) -> String {
    serde_json::to_value(v)
        .ok()
        .and_then(|v| v.as_str().map(str::to_string))
        .unwrap_or_default()
}

impl From<&Project> for ProjectView {
    fn from(p: &Project) -> Self {
        Self {
            id: p.id.clone(),
            name: p.name.clone(),
            root_path: p.root_path.clone(),
            is_no_project: p.id == NO_PROJECT_ID,
            monogram: p.monogram.clone(),
            default_branch: p.default_branch.clone(),
            default_runtime_mode: wire(&p.default_runtime_mode),
            default_provider_instance_id: p.default_provider_instance_id.clone(),
            default_model_id: p.default_model_id.clone(),
            setup_script: p.setup_script.clone(),
            auto_pull: p.auto_pull,
            updated_at_ms: p.updated_at_ms,
        }
    }
}

impl From<&ThreadSummary> for ThreadView {
    fn from(t: &ThreadSummary) -> Self {
        // `RunState` serializes as `{"kind": "<state>", ..}`; the kind is the status.
        let run = serde_json::to_value(&t.run_state).unwrap_or_default();
        let text = |k: &str| run[k].as_str().map(str::to_string);
        Self {
            id: t.id.clone(),
            project_id: Some(t.project_id.clone()).filter(|p| !p.is_empty()),
            title: t.title.clone(),
            status: text("kind").unwrap_or_else(|| "unknown".into()),
            updated_at_ms: t.updated_at_ms,
            parent_thread_id: t.parent_thread_id.clone(),
            link_origin: t.link_origin.clone(),
            branch: t.branch.clone(),
            worktree_path: t.worktree_path.clone(),
            provider_instance_id: t.provider_instance_id.clone(),
            model_id: t.model_id.clone(),
            runtime_mode: wire(&t.runtime_mode),
            interaction_mode: wire(&t.interaction_mode),
            run_id: text("run_id"),
            run_started_at_ms: run["started_at_ms"].as_i64(),
            run_duration_ms: run["duration_ms"].as_u64(),
            run_error_code: text("code"),
            run_error_message: text("message"),
            run_request_id: text("request_id"),
            limit_reset_at_ms: run["reset_at_ms"].as_i64(),
            limit_auto_resume: run["auto_resume"].as_bool(),
            settled_at_ms: t.settled_at_ms,
            snoozed_until_ms: t.snoozed_until_ms,
            pinned: t.pinned,
            group_name: t.group_name.clone(),
            is_side_chat: t.is_side_chat,
            queued_turns: t.queued_turns,
            pin_order: t.pin_order,
            active_order: t.active_order,
            auto_settle_disabled_at_ms: t.auto_settle_disabled_at_ms,
            user_unsettled_at_ms: t.user_unsettled_at_ms,
            archived_at_ms: t.archived_at_ms,
            last_seq: t.last_seq,
            pending_approvals: t.pending_approvals,
            pending_request_kind: t.pending_request_kind.clone(),
            mode: wire(&t.mode),
            diff_added: t.diff_added,
            diff_removed: t.diff_removed,
            unread: false,
            marked_unread: false,
        }
    }
}

impl From<&EnvironmentDescriptor> for EnvironmentView {
    fn from(e: &EnvironmentDescriptor) -> Self {
        Self {
            environment_id: e.environment_id.clone(),
            name: e.name.clone(),
            hostname: e.hostname.clone(),
            os: e.os.clone(),
            arch: e.arch.clone(),
            always_on: e.always_on,
            protocol_version: e.protocol_version.into(),
            min_protocol_version: e.min_protocol_version.into(),
            daemon_version: e.daemon_version.clone(),
            idle_rss_kb: e.idle_rss_kb,
            routes: e.routes.clone(),
            tailscale_ip: e.tailscale_ip.clone(),
            capabilities: e.capabilities.clone(),
            extensions: e
                .extensions
                .iter()
                .map(|x| ExtensionView {
                    id: x.id.clone(),
                    version: x.version.clone(),
                    enabled: x.enabled,
                    builtin: x.builtin,
                })
                .collect(),
        }
    }
}

impl From<&ShellSnapshot> for ShellView {
    fn from(s: &ShellSnapshot) -> Self {
        Self {
            environment_name: s.environment.name.clone(),
            projects: s.projects.iter().map(ProjectView::from).collect(),
            active_threads: s.active_threads.iter().map(ThreadView::from).collect(),
            settled_count: s.settled_count,
            environment: Some(EnvironmentView::from(&s.environment)),
            cursor_seq: s.cursor_seq,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum TimelineKind {
    User,
    Assistant,
    Tool,
    /// An approval card; `pending` until a decision is made.
    Approval {
        request_id: String,
        pending: bool,
    },
    /// A question to the user (`UserInputRequest`, `SecretRequest`); `pending` until answered.
    Question {
        request_id: String,
        pending: bool,
    },
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct TimelineItemView {
    pub id: String,
    pub ordinal: u64,
    pub kind: TimelineKind,
    pub text: String,
    /// The text is still being written (an assistant reply in progress).
    pub streaming: bool,
    /// Shown from the offline cache, not yet confirmed by the daemon: a pending approval or
    /// question on such an item may be out of date, so the UI should not act on it.
    #[serde(default, skip_serializing)]
    pub cached: bool,
    /// The kind by its wire name ("command_execution", "todo_list"...), also one that `kind`
    /// and this build do not know.
    #[serde(default)]
    #[uniffi(default = "")]
    pub item_type: String,
    #[serde(default)]
    #[uniffi(default = "")]
    pub run_id: String,
    #[serde(default)]
    #[uniffi(default = 0)]
    pub created_at_ms: i64,
    #[serde(default)]
    #[uniffi(default = 0)]
    pub updated_at_ms: i64,
    /// The other fields of the item. The whole item is at `timeline_item_json`. `None` only for a
    /// page cached by an older build.
    #[serde(default)]
    #[uniffi(default = None)]
    pub details: Option<ItemDetails>,
}

/// What a timeline row shows for an item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Described {
    pub kind: TimelineKind,
    pub text: String,
    pub streaming: bool,
}

fn other(text: impl Into<String>) -> Described {
    Described {
        kind: TimelineKind::Other,
        text: text.into(),
        streaming: false,
    }
}

fn tool(text: impl Into<String>) -> Described {
    Described {
        kind: TimelineKind::Tool,
        text: text.into(),
        streaming: false,
    }
}

/// Kind, text and streaming flag of an item. Every variant is listed on purpose: a new
/// `TurnItemKind` must be placed here by hand.
pub(crate) fn describe(kind: &TurnItemKind) -> Described {
    use TurnItemKind as K;
    match kind {
        K::UserMessage { text, .. } => Described {
            kind: TimelineKind::User,
            text: text.clone(),
            streaming: false,
        },
        K::AssistantMessage { text, streaming } => Described {
            kind: TimelineKind::Assistant,
            text: text.clone(),
            streaming: *streaming,
        },
        K::Reasoning { text, .. } => other(text.clone()),
        K::ProposedPlan {
            title, markdown, ..
        } => other(if markdown.is_empty() {
            title.clone()
        } else {
            markdown.clone()
        }),
        K::TodoList { items } => {
            let done = items.iter().filter(|i| i.status == "completed").count();
            other(format!("Todo list: {done}/{} done", items.len()))
        }
        K::CommandExecution { command, .. } => tool(command.clone()),
        K::FileChange { path, .. } => tool(path.clone()),
        K::FileSearch { query, .. } | K::WebSearch { query, .. } => tool(query.clone()),
        K::DynamicTool { name, summary, .. } => {
            tool(if summary.is_empty() { name } else { summary }.clone())
        }
        K::Subagent {
            role,
            status,
            subagent_id,
            title,
            ..
        } => {
            // The child's title when the daemon gives one, as the card of the Apple apps.
            let title = title.as_deref().filter(|t| !t.is_empty());
            let role = if role.is_empty() { subagent_id } else { role };
            other(format!("Subagent {} ({status})", title.unwrap_or(role)))
        }
        K::SubagentReport {
            title,
            outcome,
            summary,
            ..
        } => other(if summary.is_empty() {
            format!("{title} ({outcome})")
        } else {
            format!("{title} ({outcome}): {summary}")
        }),
        K::ApprovalRequest {
            request_id,
            title,
            command,
            decision,
            ..
        } => Described {
            kind: TimelineKind::Approval {
                request_id: request_id.clone(),
                pending: decision.is_none(),
            },
            text: command.clone().unwrap_or_else(|| title.clone()),
            streaming: false,
        },
        K::UserInputRequest {
            request_id,
            prompt,
            answer,
            answers,
            ..
        } => Described {
            kind: TimelineKind::Question {
                request_id: request_id.clone(),
                pending: answer.is_none() && answers.is_empty(),
            },
            text: prompt.clone(),
            streaming: false,
        },
        K::SecretRequest {
            request_id,
            label,
            answered,
            status,
            ..
        } => Described {
            kind: TimelineKind::Question {
                request_id: request_id.clone(),
                pending: !answered && status == "pending",
            },
            text: label.clone(),
            streaming: false,
        },
        K::BrowserIntervention { title, url, .. } => other(if title.is_empty() {
            url.clone()
        } else {
            title.clone()
        }),
        K::LinkRequest { hint, url, .. } => other(if hint.is_empty() {
            url.clone().unwrap_or_default()
        } else {
            hint.clone()
        }),
        K::HandoffRequest { target_env_id, .. } => other(format!("Handoff to {target_env_id}")),
        K::FeedbackRequest { prompt, .. } => other(prompt.clone()),
        K::Checkpoint { git_ref, .. } => other(format!("Checkpoint {git_ref}")),
        K::Compaction {
            tokens_before,
            tokens_after,
            ..
        } => other(format!(
            "Context compacted: {tokens_before} to {tokens_after} tokens"
        )),
        K::Handoff {
            from_provider,
            to_provider,
            summary,
            ..
        } => other(if summary.is_empty() {
            format!("{from_provider} to {to_provider}")
        } else {
            summary.clone()
        }),
        K::Fork {
            source_thread_id, ..
        } => other(format!("Forked from {source_thread_id}")),
        K::ThreadCreated { .. } => other("Thread created"),
        K::RunInterruptRequest { reason } => other(format!("Interrupt requested: {reason}")),
        K::RunInterruptResult { settled } => other(if *settled {
            "Interrupted"
        } else {
            "Interrupt not settled"
        }),
        K::SystemNotice { message, .. } => other(message.clone()),
        K::Notification { title, body } => other(if body.is_empty() {
            title.clone()
        } else {
            format!("{title}: {body}")
        }),
        K::Error { message, .. } => other(message.clone()),
        K::HtmlVisual { title, .. } => other(title.clone()),
        K::CreatedThread {
            title,
            target_thread_id,
            ..
        } => other(format!(
            "Created thread {}",
            title.as_deref().unwrap_or(target_thread_id)
        )),
        K::WorkflowOpening { workflow } => other(workflow.title.clone()),
        K::Unknown => other("Unsupported item"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::{InteractionMode, RunState, RuntimeMode};

    #[test]
    fn thread_view_uses_updated_at_and_status_kind() {
        let t = ThreadSummary {
            id: "t1".into(),
            project_id: "p1".into(),
            parent_thread_id: None,
            link_origin: None,
            title: "Title".into(),
            branch: None,
            worktree_path: None,
            provider_instance_id: "replay".into(),
            model_id: None,
            provider_session_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            run_state: RunState::Idle,
            settled_at_ms: None,
            snoozed_until_ms: None,
            pinned: false,
            group_name: None,
            is_side_chat: false,
            queued_turns: 0,
            pin_order: None,
            active_order: None,
            auto_settle_disabled_at_ms: None,
            user_unsettled_at_ms: None,
            archived_at_ms: None,
            last_seq: 0,
            pending_approvals: 0,
            pending_request_kind: None,
            mode: Default::default(),
            diff_added: 0,
            diff_removed: 0,
            updated_at_ms: 1234,
        };
        let v = ThreadView::from(&t);
        assert_eq!(v.updated_at_ms, 1234);
        assert_eq!(v.status, "idle");
        assert_eq!(v.project_id.as_deref(), Some("p1"));
    }
}
