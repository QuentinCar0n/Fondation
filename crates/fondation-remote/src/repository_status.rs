//! Local Git status of one repository listed in a thread's Git sheet (ThreadRepositoryRows.tsx
//! `repositoryRowDescription`, `vcs.status` with `includeRemote: false`).
//!
//! - `GET /api/threads/{id}/repository-status?path=<dir>`:
//!   `{ is_repository, branch, changed_files, insertions, deletions }`. The row reads
//!   "<branch> · Clean", "<branch> · 2 files · +10 −3", "Detached HEAD" when `branch` is null,
//!   or "Not a Git repository".
//!
//! Only folders inside the thread's working folder or its project root are read (403 otherwise),
//! so a connection cannot probe arbitrary paths on the host.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct RepositoryStatus {
    pub is_repository: bool,
    /// Current branch, `None` for a detached HEAD.
    pub branch: Option<String>,
    pub changed_files: u32,
    pub insertions: u32,
    pub deletions: u32,
}

fn git(dir: &Path, args: &[&str]) -> Option<String> {
    fondation_git::git_stdout(dir, args).ok()
}

/// Reads the local status of `dir` (no fetch, no remote).
pub fn read(dir: &Path) -> RepositoryStatus {
    let inside =
        git(dir, &["rev-parse", "--is-inside-work-tree"]).is_some_and(|s| s.trim() == "true");
    if !inside {
        return RepositoryStatus {
            is_repository: false,
            branch: None,
            changed_files: 0,
            insertions: 0,
            deletions: 0,
        };
    }
    let branch = git(dir, &["symbolic-ref", "--short", "-q", "HEAD"])
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let changed_files = git(
        dir,
        &["status", "--porcelain=v1", "--untracked-files=normal"],
    )
    .map(|s| s.lines().filter(|l| !l.trim().is_empty()).count() as u32)
    .unwrap_or(0);
    let numstat = git(dir, &["diff", "--no-color", "--numstat", "HEAD"])
        .or_else(|| git(dir, &["diff", "--no-color", "--numstat"]))
        .unwrap_or_default();
    let (insertions, deletions) = numstat.lines().fold((0u32, 0u32), |(a, d), line| {
        let mut it = line.split('\t');
        let add = it.next().and_then(|x| x.parse::<u32>().ok()).unwrap_or(0);
        let del = it.next().and_then(|x| x.parse::<u32>().ok()).unwrap_or(0);
        (a + add, d + del)
    });
    RepositoryStatus {
        is_repository: true,
        branch,
        changed_files,
        insertions,
        deletions,
    }
}

/// `path` lies inside one of `roots` (after resolving links). Windows: a share outside the
/// roots, given or reached through a link, is refused without opening it.
pub fn allowed(path: &Path, roots: &[PathBuf]) -> bool {
    if fondation_platform::drive_path::check(path, roots).is_err() {
        return false;
    }
    let Ok(p) = path.canonicalize() else {
        return false;
    };
    roots
        .iter()
        .filter_map(|r| r.canonicalize().ok())
        .any(|r| p.starts_with(&r))
}

#[derive(Deserialize)]
struct StatusQuery {
    path: String,
}

async fn api_status(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Query(q): Query<StatusQuery>,
) -> Result<Json<RepositoryStatus>, (StatusCode, String)> {
    let roots: Vec<PathBuf> = [
        rt.resolve_thread_cwd(&thread_id),
        rt.thread_project_root(&thread_id),
    ]
    .into_iter()
    .flatten()
    .collect();
    if roots.is_empty() {
        return Err((StatusCode::NOT_FOUND, "thread not found".into()));
    }
    let path = PathBuf::from(&q.path);
    if !allowed(&path, &roots) {
        return Err((
            StatusCode::FORBIDDEN,
            "This folder is outside the thread.".into(),
        ));
    }
    tokio::task::spawn_blocking(move || read(&path))
        .await
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

pub fn repository_status_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/api/threads/{thread_id}/repository-status",
        get(api_status),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn run(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .status()
            .unwrap()
            .success();
        assert!(ok, "git {args:?}");
    }

    #[test]
    fn clean_dirty_detached_and_plain_folder() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = tmp.path().join("api");
        std::fs::create_dir_all(&repo).unwrap();
        run(&repo, &["init", "-q", "-b", "main"]);
        run(&repo, &["config", "user.email", "t@example.com"]);
        run(&repo, &["config", "user.name", "T"]);
        std::fs::write(repo.join("a.txt"), "one\ntwo\n").unwrap();
        run(&repo, &["add", "."]);
        run(&repo, &["commit", "-q", "-m", "init"]);

        let clean = read(&repo);
        assert!(clean.is_repository);
        assert_eq!(clean.branch.as_deref(), Some("main"));
        assert_eq!(
            (clean.changed_files, clean.insertions, clean.deletions),
            (0, 0, 0)
        );

        std::fs::write(repo.join("a.txt"), "one\nthree\nfour\n").unwrap();
        std::fs::write(repo.join("new.txt"), "x\n").unwrap();
        let dirty = read(&repo);
        assert_eq!(dirty.changed_files, 2);
        assert_eq!((dirty.insertions, dirty.deletions), (2, 1));

        run(&repo, &["checkout", "-q", "--detach"]);
        assert_eq!(read(&repo).branch, None);

        let plain = tmp.path().join("plain");
        std::fs::create_dir_all(&plain).unwrap();
        assert!(!read(&plain).is_repository);
    }

    #[test]
    fn only_folders_inside_the_thread_are_read() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("project");
        std::fs::create_dir_all(root.join("api")).unwrap();
        let outside = tmp.path().join("elsewhere");
        std::fs::create_dir_all(&outside).unwrap();
        assert!(allowed(&root.join("api"), std::slice::from_ref(&root)));
        assert!(!allowed(&outside, std::slice::from_ref(&root)));
        assert!(!allowed(
            &root.join("api/../../elsewhere"),
            std::slice::from_ref(&root)
        ));
    }
}
