//! Task folder of a thread (T3 `workspace.taskFolder`, `filesystem.addTaskFolderRepository`,
//! ThreadRepositoryRows.tsx).
//!
//! A worktree thread of a project whose root is not a repository works in a plain folder,
//! `<data>/worktrees/<project>/<thread>`, holding one worktree per chosen repository at the
//! repository's relative path (`worktree_repositories.rs`). T3 calls that folder the thread's task
//! folder: its Git sheet lists the folder's repository worktrees ("This thread has no repository
//! worktrees yet." when none is left) and adds a worktree of another tracked repository ("Other
//! repositories…", "Add a worktree of a tracked repository", failure "Could not add <name>").
//!
//! - `GET /api/threads/{id}/task-folder`: `null` for a thread without a task folder, else
//!   `{ root, branch, repositories: [{ name, relative_path, repository_path, worktree_path }] }`.
//! - `POST /api/threads/{id}/task-folder/repositories` `{ repository_path }`: creates the worktree
//!   of that tracked repository on the thread's branch. 409 with git's message when it fails.
//!
//! Test hook: `FONDATION_TEST_TASK_FOLDER_ADD_FAIL` refuses every add with a 409.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;
use crate::project_repositories::{ProjectRepository, discover};
use crate::worktree_repositories::{base_for, legacy_thread_workspace, thread_workspace};

type ApiError = (StatusCode, String);

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TaskFolderRepository {
    pub name: String,
    pub relative_path: String,
    pub repository_path: String,
    pub worktree_path: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TaskFolder {
    pub root: String,
    pub branch: Option<String>,
    pub repositories: Vec<TaskFolderRepository>,
}

/// The repositories of `repos` that have a worktree in `workspace`.
pub fn folder_repositories(
    workspace: &Path,
    repos: &[ProjectRepository],
) -> Vec<TaskFolderRepository> {
    repos
        .iter()
        .filter(|r| r.relative_path != ".")
        .filter_map(|r| {
            let wt = workspace.join(&r.relative_path);
            wt.join(".git").exists().then(|| TaskFolderRepository {
                name: r.name.clone(),
                relative_path: r.relative_path.clone(),
                repository_path: r.repository_path.clone(),
                worktree_path: wt.to_string_lossy().into_owned(),
            })
        })
        .collect()
}

struct ThreadPlace {
    root: PathBuf,
    workspace: PathBuf,
    branch: Option<String>,
}

fn place(rt: &FondationRuntime, thread_id: &str) -> Result<Option<ThreadPlace>, ApiError> {
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let t = st
        .threads
        .get(thread_id)
        .ok_or((StatusCode::NOT_FOUND, "Thread not found.".to_string()))?;
    let Some(root) = st
        .projects
        .get(&t.project_id)
        .map(|p| PathBuf::from(&p.root_path))
    else {
        return Ok(None);
    };
    let Some(workspace) = t.worktree_path.as_deref().map(PathBuf::from) else {
        return Ok(None);
    };
    // Only a worktree thread of a project whose root is not a repository has a task folder,
    // in the worktrees folder or, not migrated yet, in the project's legacy one.
    let own = workspace == thread_workspace(&rt.worktrees_root(), &root, thread_id)
        || workspace == thread_workspace(&rt.default_worktrees_root(), &root, thread_id)
        || workspace == legacy_thread_workspace(&root, thread_id);
    if root.join(".git").exists() || !own {
        return Ok(None);
    }
    Ok(Some(ThreadPlace {
        root,
        workspace,
        branch: t.branch.clone(),
    }))
}

async fn api_task_folder(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<Option<TaskFolder>>, ApiError> {
    let Some(p) = place(&rt, &thread_id)? else {
        return Ok(Json(None));
    };
    let folder = tokio::task::spawn_blocking(move || {
        let repos = discover(&p.root);
        TaskFolder {
            root: p.workspace.to_string_lossy().into_owned(),
            branch: p.branch,
            repositories: folder_repositories(&p.workspace, &repos),
        }
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(Some(folder)))
}

#[derive(Deserialize)]
struct AddReq {
    repository_path: String,
}

async fn api_add(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<AddReq>,
) -> Result<Json<TaskFolderRepository>, ApiError> {
    let p = place(&rt, &thread_id)?.ok_or((
        StatusCode::CONFLICT,
        "This thread has no task folder.".to_string(),
    ))?;
    if std::env::var("FONDATION_TEST_TASK_FOLDER_ADD_FAIL")
        .map(|v| !v.is_empty() && v != "0")
        .unwrap_or(false)
    {
        return Err((
            StatusCode::CONFLICT,
            "The worktree could not be created.".into(),
        ));
    }
    let branch = p.branch.clone().filter(|b| !b.trim().is_empty()).ok_or((
        StatusCode::CONFLICT,
        "This thread has no branch.".to_string(),
    ))?;
    let git = rt.git.clone();
    tokio::task::spawn_blocking(move || {
        let repos = discover(&p.root);
        let repo = repos
            .iter()
            .find(|r| r.repository_path == req.repository_path && r.relative_path != ".")
            .ok_or((
                StatusCode::NOT_FOUND,
                "This repository is not tracked by the project.".to_string(),
            ))?;
        let wt = p.workspace.join(&repo.relative_path);
        if wt.join(".git").exists() {
            return Err((
                StatusCode::CONFLICT,
                format!("{} already has a worktree in this thread.", repo.name),
            ));
        }
        if wt.exists()
            && std::fs::read_dir(&wt)
                .map(|mut d| d.next().is_some())
                .unwrap_or(true)
        {
            return Err((
                StatusCode::CONFLICT,
                format!("{} already exists.", wt.display()),
            ));
        }
        let _ = std::fs::remove_dir(&wt);
        let repo_path = PathBuf::from(&repo.repository_path);
        let start = base_for(&repo_path, Some(&branch), false);
        git.create_worktree(&repo_path, &wt, &branch, start.as_deref())
            .map_err(|e| (StatusCode::CONFLICT, e.to_string()))?;
        Ok(TaskFolderRepository {
            name: repo.name.clone(),
            relative_path: repo.relative_path.clone(),
            repository_path: repo.repository_path.clone(),
            worktree_path: wt.to_string_lossy().into_owned(),
        })
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map(Json)
}

pub fn thread_task_folder_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/threads/{thread_id}/task-folder", get(api_task_folder))
        .route(
            "/api/threads/{thread_id}/task-folder/repositories",
            post(api_add),
        )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folder_lists_only_repositories_with_a_worktree() {
        let tmp = tempfile::tempdir().unwrap();
        let ws = tmp.path().join("ws");
        std::fs::create_dir_all(ws.join("api/.git")).unwrap();
        std::fs::create_dir_all(ws.join("web")).unwrap();
        let repos = vec![
            ProjectRepository {
                name: "api".into(),
                relative_path: "api".into(),
                repository_path: "/p/api".into(),
            },
            ProjectRepository {
                name: "web".into(),
                relative_path: "web".into(),
                repository_path: "/p/web".into(),
            },
            ProjectRepository {
                name: "p".into(),
                relative_path: ".".into(),
                repository_path: "/p".into(),
            },
        ];
        let got = folder_repositories(&ws, &repos);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].name, "api");
    }
}
