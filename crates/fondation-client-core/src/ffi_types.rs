use fondation_protocol::{Project, ShellSnapshot, ThreadSummary};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectView {
    pub id: String,
    pub name: String,
    pub root_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadView {
    pub id: String,
    pub project_id: Option<String>,
    pub title: String,
    pub status: String,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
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
