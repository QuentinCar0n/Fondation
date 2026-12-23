use fondation_protocol::{Project, ShellSnapshot, ThreadSummary, TurnItem, TurnItemKind};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ProjectView {
    pub id: String,
    pub name: String,
    pub root_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ThreadView {
    pub id: String,
    pub project_id: Option<String>,
    pub title: String,
    pub status: String,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ShellView {
    pub environment_name: String,
    pub projects: Vec<ProjectView>,
    pub active_threads: Vec<ThreadView>,
    pub settled_count: u64,
}

impl From<&Project> for ProjectView {
    fn from(p: &Project) -> Self {
        Self {
            id: p.id.clone(),
            name: p.name.clone(),
            root_path: p.root_path.clone(),
        }
    }
}

impl From<&ThreadSummary> for ThreadView {
    fn from(t: &ThreadSummary) -> Self {
        // `RunState` serializes as `{"kind": "<state>", ..}`; the kind is the status.
        let run = serde_json::to_value(&t.run_state).unwrap_or_default();
        let status = run
            .get("kind")
            .and_then(|k| k.as_str())
            .unwrap_or("unknown")
            .to_string();
        Self {
            id: t.id.clone(),
            project_id: Some(t.project_id.clone()).filter(|p| !p.is_empty()),
            title: t.title.clone(),
            status,
            updated_at_ms: t.updated_at_ms,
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

impl From<&TurnItem> for TimelineItemView {
    fn from(i: &TurnItem) -> Self {
        let d = describe(&i.kind);
        Self {
            id: i.id.clone(),
            ordinal: i.ordinal,
            kind: d.kind,
            text: d.text,
            streaming: d.streaming,
            cached: false,
        }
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
