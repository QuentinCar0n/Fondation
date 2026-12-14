//! Real worktree setup progress (T3 `WorktreeSetupSnapshot`, worktree-setup-card.tsx).
//!
//! When the daemon runs the `EnsureWorktree` effect, it records each stage as it happens:
//! fetch base branch, check out files, init submodules, run the project's setup script, start
//! agent. Clients read the live snapshot with `GET /api/threads/{thread_id}/worktree-setup`
//! (404 when the thread never had a tracked setup). Snapshots live in memory only.

use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, OnceLock};

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

pub const STAGES: [&str; 5] = ["fetch", "checkout", "submodules", "setup-script", "agent"];
const TAIL_LINES: usize = 8;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SetupStage {
    pub id: String,
    /// pending | running | done | failed | skipped | warning
    pub status: String,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub tail: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SetupSnapshot {
    /// running | done | failed | cancelled
    pub phase: String,
    pub branch: Option<String>,
    pub base_ref: Option<String>,
    pub worktree_path: Option<String>,
    pub setup_script_name: Option<String>,
    pub setup_script_command: Option<String>,
    pub stages: Vec<SetupStage>,
    pub error: Option<String>,
    pub updated_at_ms: i64,
    /// T3 `startedAt` / `endedAt` : durée affichée à droite de l'en-tête de la carte.
    #[serde(default)]
    pub started_at_ms: i64,
    #[serde(default)]
    pub ended_at_ms: Option<i64>,
}

fn table() -> &'static Mutex<HashMap<String, SetupSnapshot>> {
    static T: OnceLock<Mutex<HashMap<String, SetupSnapshot>>> = OnceLock::new();
    T.get_or_init(|| Mutex::new(HashMap::new()))
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn snapshot(thread_id: &str) -> Option<SetupSnapshot> {
    table().lock().ok()?.get(thread_id).cloned()
}

/// Handle used by the `EnsureWorktree` effect to publish stage changes.
#[derive(Clone)]
pub struct SetupTracker {
    thread_id: String,
}

impl SetupTracker {
    pub fn begin(
        thread_id: &str,
        branch: &str,
        base: Option<&str>,
        path: &Path,
        script: Option<&str>,
    ) -> Self {
        let script = script
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let snap = SetupSnapshot {
            phase: "running".into(),
            branch: Some(branch.to_string()),
            base_ref: base.map(str::to_string),
            worktree_path: Some(path.display().to_string()),
            setup_script_name: script.as_ref().map(|_| "Setup script".to_string()),
            setup_script_command: script,
            stages: STAGES
                .iter()
                .map(|id| SetupStage {
                    id: (*id).into(),
                    status: "pending".into(),
                    detail: None,
                    tail: vec![],
                })
                .collect(),
            error: None,
            updated_at_ms: now_ms(),
            started_at_ms: now_ms(),
            ended_at_ms: None,
        };
        if let Ok(mut t) = table().lock() {
            t.insert(thread_id.to_string(), snap);
        }
        Self {
            thread_id: thread_id.to_string(),
        }
    }

    fn edit(&self, f: impl FnOnce(&mut SetupSnapshot)) {
        if let Ok(mut t) = table().lock() {
            if let Some(s) = t.get_mut(&self.thread_id) {
                f(s);
                s.updated_at_ms = now_ms();
            }
        }
    }

    pub fn stage(&self, id: &str, status: &str, detail: Option<String>) {
        self.edit(|s| {
            if let Some(st) = s.stages.iter_mut().find(|st| st.id == id) {
                st.status = status.to_string();
                st.detail = detail;
            }
        });
    }

    pub fn push_tail(&self, id: &str, line: String) {
        self.edit(|s| {
            if let Some(st) = s.stages.iter_mut().find(|st| st.id == id) {
                st.tail.push(line);
                let n = st.tail.len();
                if n > TAIL_LINES {
                    st.tail.drain(..n - TAIL_LINES);
                }
            }
        });
    }

    pub fn finish(&self, phase: &str, error: Option<String>) {
        self.edit(|s| {
            s.phase = phase.to_string();
            s.error = error;
            if phase != "running" {
                s.ended_at_ms = Some(now_ms());
            }
        });
    }

    pub fn setup_command(&self) -> Option<String> {
        snapshot(&self.thread_id).and_then(|s| s.setup_script_command)
    }
}

/// `git fetch origin <base>` when the repository has an `origin` remote. Never prompts.
/// Returns `None` when there is nothing to fetch (stage skipped).
pub fn fetch_base(repo: &Path, base: Option<&str>) -> Option<Result<(), String>> {
    let has_origin = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(["remote", "get-url", "origin"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    let base = base.map(str::trim).filter(|b| !b.is_empty())?;
    if !has_origin {
        return None;
    }
    let out = Command::new("git")
        .arg("-C")
        .arg(repo)
        .env("GIT_TERMINAL_PROMPT", "0")
        .args(["fetch", "--quiet", "origin", base])
        .output();
    Some(match out {
        Ok(o) if o.status.success() => Ok(()),
        Ok(o) => Err(String::from_utf8_lossy(&o.stderr).trim().to_string()),
        Err(e) => Err(e.to_string()),
    })
}

/// Runs the project's setup script in the new worktree, streaming its output into the stage tail.
pub fn run_setup_script(tracker: &SetupTracker, cwd: &Path, script: &str) -> bool {
    tracker.push_tail("setup-script", format!("> {script}"));
    let child = Command::new("/bin/sh")
        .arg("-c")
        .arg(format!("{script} 2>&1"))
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn();
    let mut child = match child {
        Ok(c) => c,
        Err(e) => {
            tracker.push_tail("setup-script", e.to_string());
            return false;
        }
    };
    if let Some(out) = child.stdout.take() {
        for line in BufReader::new(out).lines().map_while(Result::ok) {
            tracker.push_tail("setup-script", line);
        }
    }
    child.wait().map(|s| s.success()).unwrap_or(false)
}

/// Whether the project (or any repository under it) declares submodules.
pub fn has_submodules(root: &Path) -> bool {
    root.join(".gitmodules").exists()
}

pub fn worktree_setup_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/threads/{thread_id}/worktree-setup", get(api_get))
        .route("/api/threads/{thread_id}/workspace", get(api_workspace))
}

/// T3 `useMissingWorkspace` : dossier de travail du fil (worktree, sinon racine du projet) et sa présence.
/// `change_project` : le dossier manquant est celui du projet (T3 "Change project folder"), pas un worktree.
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ThreadWorkspace {
    pub path: String,
    pub exists: bool,
    pub change_project: bool,
    pub project_id: String,
}

pub fn thread_workspace(rt: &FondationRuntime, thread_id: &str) -> Option<ThreadWorkspace> {
    let state = rt.store.load_orchestrator_state().ok()?;
    let thread = state.threads.get(thread_id)?;
    let project = state.projects.get(&thread.project_id)?;
    let (path, change_project) = match thread.worktree_path.as_deref().filter(|p| !p.is_empty()) {
        Some(wt) => (wt.to_string(), false),
        None => (project.root_path.clone(), true),
    };
    Some(ThreadWorkspace {
        exists: Path::new(&path).is_dir(),
        path,
        change_project,
        project_id: project.id.clone(),
    })
}

async fn api_workspace(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<ThreadWorkspace>, (StatusCode, String)> {
    thread_workspace(&rt, &thread_id)
        .map(Json)
        .ok_or((StatusCode::NOT_FOUND, "unknown thread".into()))
}

async fn api_get(
    State(_rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<SetupSnapshot>, (StatusCode, String)> {
    snapshot(&thread_id).map(Json).ok_or((
        StatusCode::NOT_FOUND,
        "no worktree setup for this thread".into(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracker_records_stages_tail_and_phase() {
        let dir = std::env::temp_dir().join(format!("wtsetup_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let t = SetupTracker::begin(
            "thr_wtsetup_test",
            "fondation/x",
            Some("main"),
            &dir,
            Some("echo one; echo two"),
        );
        assert_eq!(snapshot("thr_wtsetup_test").unwrap().phase, "running");
        t.stage("fetch", "skipped", None);
        t.stage("setup-script", "running", None);
        assert!(run_setup_script(&t, &dir, "echo one; echo two"));
        t.stage("setup-script", "done", None);
        t.finish("done", None);
        let s = snapshot("thr_wtsetup_test").unwrap();
        assert_eq!(s.phase, "done");
        let st = s.stages.iter().find(|s| s.id == "setup-script").unwrap();
        assert_eq!(st.tail, vec!["> echo one; echo two", "one", "two"]);
        assert_eq!(s.setup_script_name.as_deref(), Some("Setup script"));
        assert!(!run_setup_script(&t, &dir, "exit 3"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn fetch_is_skipped_without_origin() {
        let dir = std::env::temp_dir().join(format!("wtfetch_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let _ = Command::new("git")
            .arg("-C")
            .arg(&dir)
            .arg("init")
            .arg("-q")
            .status();
        assert!(fetch_base(&dir, Some("main")).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
