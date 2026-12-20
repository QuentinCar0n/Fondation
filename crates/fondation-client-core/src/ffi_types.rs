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
        // The summary has no update timestamp of its own: use the run start, else the settle time.
        let updated_at_ms = run
            .get("started_at_ms")
            .and_then(|v| v.as_i64())
            .or(t.settled_at_ms)
            .unwrap_or(0);
        Self {
            id: t.id.clone(),
            project_id: Some(t.project_id.clone()).filter(|p| !p.is_empty()),
            title: t.title.clone(),
            status,
            updated_at_ms,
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
