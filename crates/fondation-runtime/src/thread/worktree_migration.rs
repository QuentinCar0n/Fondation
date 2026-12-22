//! Moves thread worktrees made by older builds out of the repository.
//!
//! Older builds created a thread's worktree at `<project>/.fondation-worktrees/<thread>`, inside
//! the main checkout and not ignored: the checkout always looked dirty and "commit all" recorded
//! the worktree as a gitlink. New worktrees go to `<data>/worktrees/<project>/<thread>`
//! (`worktree_repositories::thread_workspace`), outside the repository.
//!
//! On `fondationd up`, before boot recovery and before clients connect, for the projects the
//! store shows with a thread still bound to a legacy worktree (and only those: no other project
//! folder is touched before the listener is bound, see [`projects_with_legacy_threads`]):
//! - the repository gets `/.fondation-worktrees/` in its `.git/info/exclude`, so whatever stays
//!   there never dirties the checkout again (every other project with the legacy folder gets
//!   it after the listener is bound, from [`exclude_legacy_folders`]);
//! - each legacy worktree bound to a thread moves with `git worktree move`: branch, commits,
//!   uncommitted and untracked files go with it, nothing is deleted. The threads bound to it
//!   follow (`WorktreeRelocated`), drop their provider session (opened in the old folder) and
//!   replay their context on the next turn.
//!
//! A worktree is left in place (and logged) when git refuses the move (locked worktree,
//! submodules), when it holds other repositories' worktrees (multi-repository task folder), or
//! when the destination already exists. Nothing here ever removes a file.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use fondation_git::LEGACY_WORKTREES_DIR;
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use tracing::{info, warn};

use crate::CoreRuntime;
use crate::thread::worktree_repositories::thread_workspace;
use crate::thread::{project_repositories, timeline};

/// What the migration did, for logs and tests.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct MigrationReport {
    /// `(old, new)` worktree folders moved.
    pub moved: Vec<(PathBuf, PathBuf)>,
    /// `(folder, reason)` legacy worktrees left in place.
    pub kept: Vec<(PathBuf, String)>,
    /// Repositories whose `info/exclude` now lists the legacy folder.
    pub excluded: Vec<PathBuf>,
}

/// Legacy workspace folder (`<root>/.fondation-worktrees/<name>`) holding `worktree`, if any.
/// Returns `(workspace, bound)`: the workspace under `root` as the project spells it, and the
/// same folder as the thread spells it (they differ when one path goes through a symlink, such
/// as `/tmp` and `/private/tmp`).
fn legacy_workspace(root: &Path, worktree: &Path) -> Option<(PathBuf, PathBuf)> {
    let base = root.join(LEGACY_WORKTREES_DIR);
    if let Ok(rest) = worktree.strip_prefix(&base) {
        let ws = base.join(rest.components().next()?);
        return Some((ws.clone(), ws));
    }
    let real_base = base.canonicalize().ok()?;
    let rest = worktree.canonicalize().ok()?;
    let rest = rest.strip_prefix(&real_base).ok()?;
    let name = rest.components().next()?;
    // Drop what lies below the workspace folder from the thread's own spelling.
    let mut bound = worktree.to_path_buf();
    for _ in 1..rest.components().count() {
        bound.pop();
    }
    Some((base.join(name), bound))
}

/// Runs the migration once (see the module comment).
pub fn migrate_legacy_worktrees(rt: &Arc<CoreRuntime>) -> MigrationReport {
    let mut report = MigrationReport::default();
    let state = match rt.store.load_orchestrator_state() {
        Ok(s) => s,
        Err(e) => {
            warn!(error = %e, "worktree_migration_state_unavailable");
            return report;
        }
    };
    let worktrees_root = rt.worktrees_root();
    let pattern = format!("/{LEGACY_WORKTREES_DIR}/");
    let candidates = projects_with_legacy_threads(&state);
    for project in state.projects.values() {
        // Chosen from the store alone: this runs before the listener is bound, and touching a
        // project folder on the Desktop or in Documents makes macOS hold the call until the
        // user answers its privacy prompt. The daemon then never listened at first launch.
        if !candidates.contains(&project.id) {
            continue;
        }
        let root = PathBuf::from(&project.root_path);
        if !root.join(LEGACY_WORKTREES_DIR).is_dir() {
            continue;
        }
        let root_is_repo = root.join(".git").exists();
        if root_is_repo {
            match rt.git.exclude_path(&root, &pattern) {
                Ok(()) => report.excluded.push(root.clone()),
                Err(e) => {
                    warn!(project = %project.id, error = %e, "worktree_migration_exclude_failed")
                }
            }
        }
        // Legacy workspace folder -> threads bound to it (or to a folder below it).
        // Workspace -> (spellings of it in thread bindings, threads bound to it or below it).
        let mut workspaces: BTreeMap<PathBuf, (BTreeSet<PathBuf>, Vec<String>)> = BTreeMap::new();
        for t in state
            .threads
            .values()
            .filter(|t| t.project_id == project.id)
        {
            let Some(wt) = t.worktree_path.as_deref() else {
                continue;
            };
            if let Some((ws, bound)) = legacy_workspace(&root, Path::new(wt)) {
                let entry = workspaces.entry(ws).or_default();
                entry.0.insert(bound);
                entry.1.push(t.id.clone());
            }
        }
        for (ws, (spellings, threads)) in workspaces {
            let keep = |report: &mut MigrationReport, why: &str| {
                warn!(project = %project.id, folder = %ws.display(), reason = why, "worktree_migration_kept");
                report.kept.push((ws.clone(), why.to_string()));
            };
            if !ws.exists() {
                continue;
            }
            if !root_is_repo || !ws.join(".git").is_file() {
                keep(
                    &mut report,
                    "not a single worktree of the project repository",
                );
                continue;
            }
            if project_repositories::discover(&ws).len() > 1 {
                keep(&mut report, "holds other repository worktrees");
                continue;
            }
            let name = ws
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let target = thread_workspace(&worktrees_root, &root, &name);
            if target.exists() {
                keep(&mut report, "destination already exists");
                continue;
            }
            if let Err(e) = rt.git.move_worktree(&root, &ws, &target) {
                keep(&mut report, &e.to_string());
                continue;
            }
            let res = spellings.iter().try_for_each(|from| {
                rt.dispatch(CommandEnvelope {
                    idempotency_key: format!("wt_relocate_{}", from.display()),
                    command: OrchestrationCommand::WorktreeRelocated {
                        from_path: from.display().to_string(),
                        to_path: target.display().to_string(),
                    },
                })
                .map(|_| ())
            });
            if let Err(e) = res {
                // The folder moved but the threads still point to the old place: put it back.
                warn!(folder = %ws.display(), error = %e, "worktree_migration_relocate_failed");
                if let Err(e) = rt.git.move_worktree(&root, &target, &ws) {
                    warn!(folder = %target.display(), error = %e, "worktree_migration_move_back_failed");
                }
                keep(&mut report, "thread update refused");
                continue;
            }
            for t in &threads {
                timeline::mark_context_replay(&rt.store, t);
            }
            info!(from = %ws.display(), to = %target.display(), threads = threads.len(), "worktree_migrated");
            report.moved.push((ws, target));
        }
    }
    report
}

/// Projects with a thread still bound to a folder under a legacy worktrees folder, read from
/// the store only (no file system access). A thread may spell the folder through a symlink,
/// so the test is on the folder name, not on the project root.
pub fn projects_with_legacy_threads(
    state: &fondation_orchestrator::OrchestratorState,
) -> BTreeSet<String> {
    let marker = format!("/{LEGACY_WORKTREES_DIR}/");
    // Windows paths are spelled with backslashes.
    let windows_marker = format!("\\{LEGACY_WORKTREES_DIR}\\");
    state
        .threads
        .values()
        .filter(|t| {
            t.worktree_path.as_deref().is_some_and(|wt| {
                wt.contains(&marker) || (cfg!(windows) && wt.contains(&windows_marker))
            })
        })
        .map(|t| t.project_id.clone())
        .collect()
}

/// Adds `/.fondation-worktrees/` to `info/exclude` of every project repository that still has
/// the legacy folder, so what stays there never dirties the checkout. It touches every project
/// folder: run it after the listener is bound, on a blocking thread (see
/// [`migrate_legacy_worktrees`]). Returns the repositories whose exclude file lists it.
pub fn exclude_legacy_folders(rt: &Arc<CoreRuntime>) -> Vec<PathBuf> {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return Vec::new();
    };
    let pattern = format!("/{LEGACY_WORKTREES_DIR}/");
    let mut excluded = Vec::new();
    for project in state.projects.values() {
        let root = PathBuf::from(&project.root_path);
        if !root.join(LEGACY_WORKTREES_DIR).is_dir() || !root.join(".git").exists() {
            continue;
        }
        match rt.git.exclude_path(&root, &pattern) {
            Ok(()) => excluded.push(root),
            Err(e) => warn!(project = %project.id, error = %e, "worktree_migration_exclude_failed"),
        }
    }
    excluded
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_orchestrator::decide;
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use std::process::Command;

    fn git(dir: &Path, args: &[&str]) -> String {
        let o = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args([
                "-c",
                "user.email=t@t",
                "-c",
                "user.name=t",
                "-c",
                "commit.gpgsign=false",
            ])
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

    fn commit(rt: &CoreRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    #[tokio::test]
    async fn legacy_worktree_moves_out_with_its_work_and_threads_follow() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("repo");
        std::fs::create_dir_all(&root).unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        std::fs::write(root.join("a.txt"), "a\n").unwrap();
        git(&root, &["add", "."]);
        git(&root, &["commit", "-qm", "init"]);
        let old = root.join(LEGACY_WORKTREES_DIR).join("thr_aaaa1111");
        git(
            &root,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "fondation/thr_aaaa",
                old.to_str().unwrap(),
            ],
        );
        std::fs::write(old.join("NOTES.md"), "wip\n").unwrap();
        git(&old, &["commit", "-qam", "x", "--allow-empty"]);
        // A second legacy folder nobody is bound to stays where it is.
        std::fs::create_dir_all(root.join(LEGACY_WORKTREES_DIR).join("orphan")).unwrap();

        let data = tmp.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        let id = HostIdentity::load_or_create(&data.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&data.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(data.join("assets")).unwrap());
        let rt = Arc::new(CoreRuntime::new(
            id,
            store,
            assets,
            Arc::new(ProviderRegistry::default()),
            0,
        ));
        commit(
            &rt,
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "repo".into(),
                root_path: root.display().to_string(),
            },
        );
        for (tid, wt) in [
            ("thr_aaaa1111", true),
            ("thr_child", true),
            ("thr_main", false),
        ] {
            commit(
                &rt,
                tid,
                OrchestrationCommand::CreateThread {
                    thread_id: tid.into(),
                    project_id: "p1".into(),
                    title: tid.into(),
                    provider_instance_id: "replay".into(),
                    model_id: None,
                    runtime_mode: fondation_protocol::RuntimeMode::Auto,
                    interaction_mode: fondation_protocol::InteractionMode::Default,
                    use_worktree: false,
                    base_branch: None,
                    parent_thread_id: None,
                    link_origin: None,
                    is_side_chat: false,
                },
            );
            if wt {
                commit(
                    &rt,
                    &format!("wt_{tid}"),
                    OrchestrationCommand::WorktreeBound {
                        thread_id: tid.into(),
                        branch: "fondation/thr_aaaa".into(),
                        // The child spells the folder through the symlink-free path (macOS
                        // temp dirs live under the `/var` -> `/private/var` link).
                        worktree_path: if tid == "thr_child" {
                            old.canonicalize().unwrap().display().to_string()
                        } else {
                            old.display().to_string()
                        },
                    },
                );
                commit(
                    &rt,
                    &format!("sess_{tid}"),
                    OrchestrationCommand::ProviderSessionBound {
                        thread_id: tid.into(),
                        session_id: "s".into(),
                    },
                );
            }
        }
        assert!(git(&root, &["status", "--porcelain"]).contains(LEGACY_WORKTREES_DIR));

        let report = migrate_legacy_worktrees(&rt);

        let target = rt
            .worktrees_root()
            .join(crate::thread::worktree_repositories::project_dir_name(
                &root,
            ))
            .join("thr_aaaa1111");
        assert_eq!(report.moved, vec![(old.clone(), target.clone())]);
        assert_eq!(report.excluded, vec![root.clone()]);
        assert!(!old.exists());
        assert_eq!(
            std::fs::read_to_string(target.join("NOTES.md")).unwrap(),
            "wip\n"
        );
        assert_eq!(git(&target, &["status", "--porcelain"]), "?? NOTES.md\n");
        assert_eq!(
            git(&target, &["branch", "--show-current"]).trim(),
            "fondation/thr_aaaa"
        );
        // Main checkout is clean, the orphan folder is untouched.
        assert_eq!(git(&root, &["status", "--porcelain"]), "");
        assert!(root.join(LEGACY_WORKTREES_DIR).join("orphan").exists());

        let st = rt.store.load_orchestrator_state().unwrap();
        for tid in ["thr_aaaa1111", "thr_child"] {
            let t = &st.threads[tid];
            assert_eq!(
                t.worktree_path.as_deref(),
                Some(target.display().to_string().as_str())
            );
            assert_eq!(t.provider_session_id, None);
        }
        assert_eq!(st.threads["thr_main"].worktree_path, None);
        assert_eq!(rt.resolve_thread_cwd("thr_child"), Some(target.clone()));

        // A second run finds nothing left to move.
        let again = migrate_legacy_worktrees(&rt);
        assert!(again.moved.is_empty());
        let exclude = std::fs::read_to_string(root.join(".git/info/exclude")).unwrap();
        assert_eq!(exclude.matches("/.fondation-worktrees/").count(), 1);
    }

    /// Before the listener is bound, the migration touches only projects the store shows with
    /// a thread bound to a legacy worktree: a project folder on the Desktop made macOS hold the
    /// boot on its privacy prompt. Other projects get the exclude line after the bind.
    #[test]
    fn boot_pass_leaves_projects_without_legacy_threads_to_the_later_exclude_pass() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("repo");
        std::fs::create_dir_all(root.join(LEGACY_WORKTREES_DIR).join("orphan")).unwrap();
        std::fs::write(root.join(LEGACY_WORKTREES_DIR).join("orphan/x.txt"), "x\n").unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        std::fs::write(root.join("a.txt"), "a\n").unwrap();
        git(&root, &["add", "a.txt"]);
        git(&root, &["commit", "-qm", "init"]);
        let data = tmp.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        let rt = Arc::new(CoreRuntime::new(
            HostIdentity::load_or_create(&data.join("id.json")).unwrap(),
            Arc::new(FondationStore::open(&data.join("db")).unwrap()),
            Arc::new(AssetStore::new(data.join("assets")).unwrap()),
            Arc::new(ProviderRegistry::default()),
            0,
        ));
        for (id, path) in [("p1", root.clone()), ("p2", tmp.path().join("missing"))] {
            commit(
                &rt,
                id,
                OrchestrationCommand::CreateProject {
                    project_id: id.into(),
                    name: id.into(),
                    root_path: path.display().to_string(),
                },
            );
        }
        let st = rt.store.load_orchestrator_state().unwrap();
        assert!(projects_with_legacy_threads(&st).is_empty());

        let report = migrate_legacy_worktrees(&rt);
        assert_eq!(report, MigrationReport::default());
        assert!(
            !root.join(".git/info/exclude").exists() || {
                let e = std::fs::read_to_string(root.join(".git/info/exclude")).unwrap();
                !e.contains("/.fondation-worktrees/")
            }
        );

        assert_eq!(exclude_legacy_folders(&rt), vec![root.clone()]);
        assert_eq!(git(&root, &["status", "--porcelain"]), "");
    }
}
