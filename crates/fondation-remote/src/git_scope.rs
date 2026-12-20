//! Thread scope of the project git routes (the app runs every git action in the thread's own working
//! directory).
//!
//! `/api/projects/{project_id}/git/*` and the pull request routes take an optional
//! `?thread_id=<id>`. With it, the route works in that thread's working directory: its worktree
//! (on the thread's branch) when it has one, else the project root. Without it, the project root,
//! as before. A thread of another project is refused, so a stale client can never commit a
//! worktree thread's files into the wrong checkout.

use std::path::PathBuf;

use axum::http::StatusCode;
use serde::Deserialize;

use crate::FondationRuntime;

/// `?thread_id=` of a project git route.
#[derive(Debug, Default, Clone, Deserialize)]
pub struct GitScope {
    #[serde(default)]
    pub thread_id: Option<String>,
}

impl GitScope {
    fn thread(&self) -> Option<&str> {
        self.thread_id
            .as_deref()
            .map(str::trim)
            .filter(|t| !t.is_empty())
    }
}

/// Folder a project git route works in (see the module comment).
pub fn root(
    rt: &FondationRuntime,
    project_id: &str,
    scope: &GitScope,
) -> Result<PathBuf, (StatusCode, String)> {
    let Some(thread_id) = scope.thread() else {
        return rt
            .resolve_project_root(project_id)
            .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()));
    };
    let belongs = rt.with_locations(|idx| {
        idx.threads
            .get(thread_id)
            .map(|t| t.project_id == project_id)
    });
    match belongs {
        Some(true) => rt
            .resolve_thread_cwd(thread_id)
            .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".into())),
        Some(false) => Err((
            StatusCode::BAD_REQUEST,
            format!("thread {thread_id} does not belong to project {project_id}"),
        )),
        None => Err((StatusCode::NOT_FOUND, "thread not found".into())),
    }
}

/// Shared fixture of the git scope and checkpoint revert tests: a runtime on a temp data dir and
/// a temp git repository registered as project `p1`.
#[cfg(test)]
pub(crate) mod test_support {
    use std::path::{Path, PathBuf};
    use std::process::Command;
    use std::sync::Arc;

    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_orchestrator::decide;
    use fondation_protocol::{OrchestrationCommand, OutboxEffect};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;

    use crate::FondationRuntime;

    pub fn git(dir: &Path, args: &[&str]) -> String {
        let o = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .unwrap();
        assert!(
            o.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&o.stderr)
        );
        String::from_utf8_lossy(&o.stdout).to_string()
    }

    pub struct Fixture {
        pub _tmp: tempfile::TempDir,
        pub root: PathBuf,
        pub rt: Arc<FondationRuntime>,
    }

    pub fn fixture() -> Fixture {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("repo");
        std::fs::create_dir_all(&root).unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        git(&root, &["config", "user.email", "t@t"]);
        git(&root, &["config", "user.name", "t"]);
        git(&root, &["config", "commit.gpgsign", "false"]);
        std::fs::write(root.join("calc.py"), "def add(a, b):\n    return a + b\n").unwrap();
        git(&root, &["add", "."]);
        git(&root, &["commit", "-qm", "init"]);
        let data = tmp.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        let id = HostIdentity::load_or_create(&data.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&data.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(data.join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        commit(
            &rt,
            "p1",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "repo".into(),
                root_path: root.display().to_string(),
            },
        );
        Fixture {
            _tmp: tmp,
            root,
            rt,
        }
    }

    /// Decides and commits `cmd` without running its effects; returns them.
    pub fn commit(
        rt: &FondationRuntime,
        key: &str,
        cmd: OrchestrationCommand,
    ) -> Vec<OutboxEffect> {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
        d.effects
    }

    /// New thread `tid` of `p1`; with `worktree`, its worktree is created like the daemon does.
    pub async fn thread(rt: &Arc<FondationRuntime>, tid: &str, worktree: bool) {
        let effects = commit(
            rt,
            &format!("ct_{tid}"),
            OrchestrationCommand::CreateThread {
                thread_id: tid.into(),
                project_id: "p1".into(),
                title: tid.into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: fondation_protocol::RuntimeMode::Auto,
                interaction_mode: fondation_protocol::InteractionMode::Default,
                use_worktree: worktree,
                base_branch: Some("main".into()),
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
        for e in effects {
            if matches!(e, OutboxEffect::EnsureWorktree { .. }) {
                Arc::clone(rt).execute_effect(e).await;
            }
        }
    }

    /// One finished turn: user message, then the checkpoint the daemon captures at the end.
    pub async fn turn(rt: &Arc<FondationRuntime>, tid: &str, run: &str) {
        commit(
            rt,
            &format!("send_{run}"),
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: tid.into(),
                run_id: run.into(),
                text: format!("turn {run}"),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        );
        let effects = commit(
            rt,
            &format!("done_{run}"),
            OrchestrationCommand::ProviderTurnCompleted {
                thread_id: tid.into(),
                run_id: run.into(),
            },
        );
        for e in effects {
            if matches!(e, OutboxEffect::CaptureCheckpoint { .. }) {
                Arc::clone(rt).execute_effect(e).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use axum::Json;
    use axum::extract::{Path as AxumPath, Query, State};

    use super::test_support::{fixture, git, thread};
    use super::*;

    fn scope(t: Option<&str>) -> Query<GitScope> {
        Query(GitScope {
            thread_id: t.map(String::from),
        })
    }

    /// Pilot bug 1: a commit from a worktree thread must land on the thread's branch, in its
    /// worktree, never on the main checkout (and never as a gitlink).
    #[tokio::test]
    async fn worktree_thread_git_routes_act_on_the_worktree() {
        let f = fixture();
        let rt = Arc::clone(&f.rt);
        thread(&rt, "thr_76a49973", true).await;
        thread(&rt, "thr_main0001", false).await;
        let wt = rt.resolve_thread_cwd("thr_76a49973").unwrap();
        assert!(wt.starts_with(rt.worktrees_root()), "{}", wt.display());
        assert!(!f.root.join(fondation_git::LEGACY_WORKTREES_DIR).exists());
        std::fs::write(wt.join("NOTES.md"), "worktree note\n").unwrap();
        // Main checkout stays clean while the worktree has work.
        assert_eq!(git(&f.root, &["status", "--porcelain"]), "");

        // Status: worktree branch with the thread, main checkout without.
        let Json(st) = crate::api_git_status(
            State(Arc::clone(&rt)),
            AxumPath("p1".into()),
            scope(Some("thr_76a49973")),
        )
        .await
        .unwrap();
        assert_eq!(st.branch.as_deref(), Some("fondation/thr_76a4"));
        assert_eq!(st.dirty_files, 1);
        let Json(st) =
            crate::api_git_status(State(Arc::clone(&rt)), AxumPath("p1".into()), scope(None))
                .await
                .unwrap();
        assert_eq!(st.branch.as_deref(), Some("main"));
        assert_eq!(st.dirty_files, 0);
        let Json(st) = crate::api_git_status(
            State(Arc::clone(&rt)),
            AxumPath("p1".into()),
            scope(Some("thr_main0001")),
        )
        .await
        .unwrap();
        assert_eq!(st.branch.as_deref(), Some("main"));

        // Changed files (Commit dialog) list the worktree file.
        let scoped_root = root(&rt, "p1", &scope(Some("thr_76a49973")).0).unwrap();
        assert_eq!(scoped_root, wt);
        let files = crate::git_actions::changed_files(&scoped_root).unwrap();
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].path, "NOTES.md");

        let main_head = git(&f.root, &["rev-parse", "main"]);
        let Json(out) = crate::api_git_commit(
            State(Arc::clone(&rt)),
            AxumPath("p1".into()),
            scope(Some("thr_76a49973")),
            Json(crate::CommitReq {
                message: "Add notes".into(),
            }),
        )
        .await
        .unwrap();
        assert!(out["output"].is_string());
        assert_eq!(
            git(&f.root, &["rev-parse", "main"]),
            main_head,
            "main untouched"
        );
        let tree = git(&f.root, &["ls-tree", "-r", "fondation/thr_76a4"]);
        assert!(tree.contains("NOTES.md"), "{tree}");
        assert!(!tree.contains("160000"), "{tree}");
        assert_eq!(git(&wt, &["status", "--porcelain"]), "");
        assert_eq!(git(&f.root, &["status", "--porcelain"]), "");

        // A thread of another project, or an unknown thread, is refused.
        let err = crate::api_git_status(
            State(Arc::clone(&rt)),
            AxumPath("p_other".into()),
            scope(Some("thr_76a49973")),
        )
        .await
        .err()
        .unwrap();
        assert_eq!(err.0, StatusCode::BAD_REQUEST);
        let err = crate::api_git_status(
            State(Arc::clone(&rt)),
            AxumPath("p1".into()),
            scope(Some("thr_nope")),
        )
        .await
        .err()
        .unwrap();
        assert_eq!(err.0, StatusCode::NOT_FOUND);
    }
}
