//! Actions Git de la carte environnement de T3 (GitActionsControl) :
//! liste des fichiers modifiés (dialogue Commit), commit d'une sélection avec message
//! auto-généré et branche neuve optionnelle, `git init` ("Initialize Git") et
//! publication vers un dépôt distant ("Publish repository").

use std::path::Path;
use std::process::Command;
use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::FondationRuntime;
use crate::git_scope::GitScope;

pub fn git_actions_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route(
            "/api/projects/{project_id}/git/changed-files",
            get(api_changed_files),
        )
        .route(
            "/api/projects/{project_id}/git/commit-selected",
            post(api_commit_selected),
        )
        .route("/api/projects/{project_id}/git/init", post(api_init))
        .route("/api/projects/{project_id}/git/publish", post(api_publish))
        .route(
            "/api/threads/{thread_id}/worktree",
            post(api_thread_worktree),
        )
}

#[derive(Debug, Deserialize)]
pub struct ThreadWorktreeReq {
    pub base_branch: String,
    pub branch: String,
}

/// T3 GitBranchesSheet "Create worktree": new branch from `base_branch` in the thread's own
/// worktree folder, then the thread moves there (`WorktreeBound`).
async fn api_thread_worktree(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<ThreadWorktreeReq>,
) -> Result<Json<Value>, ApiErr> {
    let base = req.base_branch.trim().to_string();
    let branch = req.branch.trim().to_string();
    if base.is_empty() || branch.is_empty() {
        return Err((
            StatusCode::BAD_REQUEST,
            "Enter a base branch and a new branch.".into(),
        ));
    }
    let root = rt
        .thread_project_root(&thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".into()))?;
    let path =
        crate::worktree_repositories::thread_workspace(&rt.worktrees_root(), &root, &thread_id);
    let git = Arc::clone(&rt.git);
    let (p, b) = (path.clone(), branch.clone());
    tokio::task::spawn_blocking(move || git.create_worktree(&root, &p, &b, Some(base.as_str())))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    let worktree_path = path.display().to_string();
    rt.dispatch(fondation_protocol::CommandEnvelope {
        idempotency_key: format!("wt_move_{thread_id}_{branch}"),
        command: fondation_protocol::OrchestrationCommand::WorktreeBound {
            thread_id,
            branch: branch.clone(),
            worktree_path: worktree_path.clone(),
        },
    })
    .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(
        json!({ "branch": branch, "worktree_path": worktree_path }),
    ))
}

type ApiErr = (StatusCode, String);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChangedFile {
    pub path: String,
    /// Code porcelain v1 sur deux lettres ("M ", "??", "A "...).
    pub status: String,
}

#[derive(Debug, Deserialize)]
pub struct CommitSelectedReq {
    #[serde(default)]
    pub message: String,
    pub files: Vec<String>,
    /// "Commit on new branch" : branche créée (checkout -b) avant le commit.
    #[serde(default)]
    pub new_branch: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct PublishReq {
    /// URL ou chemin du dépôt distant. Vide avec provider "github" : `gh repo create`.
    #[serde(default)]
    pub repository: String,
    #[serde(default = "default_remote")]
    pub remote: String,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub public: bool,
    /// "ssh" or "https" (Advanced > Protocol): the form of the remote URL. Empty keeps the
    /// repository as typed and lets `gh` use its own `git_protocol`.
    #[serde(default)]
    pub protocol: String,
}

/// Host of a provider when the repository is typed as `owner/name`.
fn provider_host(provider: &str) -> Option<&'static str> {
    match provider {
        "github" => Some("github.com"),
        "gitlab" => Some("gitlab.com"),
        _ => None,
    }
}

/// The remote URL in the chosen protocol. `owner/name` becomes a URL on the provider's host;
/// `https://host/owner/name(.git)` and `git@host:owner/name(.git)` switch form. Anything else
/// (a local path, `ssh://` with a port, another scheme) is left as typed.
pub fn remote_url(repository: &str, provider: &str, protocol: &str) -> String {
    let repo = repository.trim();
    if protocol != "ssh" && protocol != "https" {
        return repo.to_string();
    }
    let parsed = if let Some(rest) = repo.strip_prefix("https://") {
        rest.split_once('/')
            .map(|(h, p)| (h.to_string(), p.to_string()))
    } else if let Some(rest) = repo.strip_prefix("git@") {
        rest.split_once(':')
            .map(|(h, p)| (h.to_string(), p.to_string()))
    } else if !repo.starts_with('/')
        && !repo.starts_with('.')
        && !repo.starts_with('~')
        && !repo.contains(':')
        && repo.matches('/').count() == 1
    {
        provider_host(provider).map(|h| (h.to_string(), repo.to_string()))
    } else {
        None
    };
    let Some((host, path)) = parsed else {
        return repo.to_string();
    };
    let path = path.trim_end_matches('/').trim_end_matches(".git");
    if host.is_empty() || path.is_empty() || path.split('/').any(str::is_empty) {
        return repo.to_string();
    }
    if protocol == "ssh" {
        format!("git@{host}:{path}.git")
    } else {
        format!("https://{host}/{path}.git")
    }
}

fn default_remote() -> String {
    "origin".into()
}

fn git(root: &Path, args: &[&str]) -> Result<String, String> {
    fondation_git::git_stdout(root, args).map_err(fondation_git::GitError::message)
}

pub fn changed_files(root: &Path) -> Result<Vec<ChangedFile>, String> {
    let out = git(root, &["status", "--porcelain=v1", "--untracked-files=all"])?;
    Ok(out
        .lines()
        .filter(|l| l.len() > 3)
        .map(|l| {
            let path = l[3..]
                .rsplit(" -> ")
                .next()
                .unwrap_or(&l[3..])
                .trim_matches('"')
                .to_string();
            ChangedFile {
                path,
                status: l[..2].to_string(),
            }
        })
        .collect())
}

/// Message auto-généré quand le champ est vide ("Leave empty to auto-generate").
pub fn auto_message(files: &[String]) -> String {
    match files {
        [one] => format!("Update {one}"),
        _ => format!("Update {} files", files.len()),
    }
}

pub fn commit_selected(root: &Path, req: &CommitSelectedReq) -> Result<String, String> {
    if req.files.is_empty() {
        return Err("Select at least one file to commit.".into());
    }
    if let Some(b) = req.new_branch.as_deref().filter(|b| !b.trim().is_empty()) {
        git(root, &["checkout", "-b", b.trim()])?;
    }
    let mut add = vec!["add", "--"];
    add.extend(req.files.iter().map(String::as_str));
    git(root, &add)?;
    let msg = if req.message.trim().is_empty() {
        auto_message(&req.files)
    } else {
        req.message.trim().to_string()
    };
    let mut commit = vec!["commit", "-m", msg.as_str(), "--"];
    commit.extend(req.files.iter().map(String::as_str));
    git(root, &commit)?;
    Ok(msg)
}

pub fn init_repo(root: &Path) -> Result<(), String> {
    git(root, &["init"]).map(|_| ())
}

pub fn publish(root: &Path, req: &PublishReq) -> Result<String, String> {
    let remote = if req.remote.trim().is_empty() {
        "origin"
    } else {
        req.remote.trim()
    };
    if req.repository.trim().is_empty() {
        if req.provider != "github" || req.name.trim().is_empty() {
            return Err("Enter a repository to push to.".into());
        }
        let vis = if req.public { "--public" } else { "--private" };
        // With a protocol chosen, `gh` creates the repository and the remote, then the remote URL
        // takes that protocol before the push (gh would use its own git_protocol setting).
        let pinned = req.protocol == "ssh" || req.protocol == "https";
        let mut args = vec![
            "repo",
            "create",
            req.name.trim(),
            vis,
            "--source",
            ".",
            "--remote",
            remote,
        ];
        if !pinned {
            args.push("--push");
        }
        let out = Command::new("gh")
            .current_dir(root)
            .args(&args)
            .output()
            .map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
        }
        let created = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if pinned {
            let current = git(root, &["remote", "get-url", remote])?;
            let url = remote_url(current.trim(), "github", &req.protocol);
            git(root, &["remote", "set-url", remote, &url])?;
            git(root, &["push", "-u", remote, "HEAD"])?;
        }
        return Ok(created);
    }
    let url = remote_url(&req.repository, &req.provider, &req.protocol);
    let existing = git(root, &["remote"]).unwrap_or_default();
    if existing.lines().any(|l| l.trim() == remote) {
        git(root, &["remote", "set-url", remote, &url])?;
    } else {
        git(root, &["remote", "add", remote, &url])?;
    }
    git(root, &["push", "-u", remote, "HEAD"])?;
    Ok(url)
}

fn root_of(rt: &FondationRuntime, project_id: &str) -> Result<std::path::PathBuf, ApiErr> {
    rt.resolve_project_root(project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".into()))
}

async fn api_changed_files(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(scope): Query<GitScope>,
) -> Result<Json<Vec<ChangedFile>>, ApiErr> {
    let root = crate::git_scope::root(&rt, &project_id, &scope)?;
    tokio::task::spawn_blocking(move || changed_files(&root))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(|e| (StatusCode::BAD_REQUEST, e))
}

async fn api_commit_selected(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(scope): Query<GitScope>,
    Json(req): Json<CommitSelectedReq>,
) -> Result<Json<Value>, ApiErr> {
    let root = crate::git_scope::root(&rt, &project_id, &scope)?;
    let msg = tokio::task::spawn_blocking(move || commit_selected(&root, &req))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "message": msg })))
}

async fn api_init(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Value>, ApiErr> {
    let root = root_of(&rt, &project_id)?;
    tokio::task::spawn_blocking(move || init_repo(&root))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "ok": true })))
}

async fn api_publish(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(scope): Query<GitScope>,
    Json(req): Json<PublishReq>,
) -> Result<Json<Value>, ApiErr> {
    let root = crate::git_scope::root(&rt, &project_id, &scope)?;
    let url = tokio::task::spawn_blocking(move || publish(&root, &req))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "url": url })))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo() -> tempfile::TempDir {
        let d = tempfile::tempdir().unwrap();
        git(d.path(), &["init", "-q", "-b", "main"]).unwrap();
        git(d.path(), &["config", "user.email", "t@t"]).unwrap();
        git(d.path(), &["config", "user.name", "t"]).unwrap();
        git(d.path(), &["config", "commit.gpgsign", "false"]).unwrap();
        std::fs::write(d.path().join("a.txt"), "a").unwrap();
        git(d.path(), &["add", "."]).unwrap();
        git(d.path(), &["commit", "-qm", "init"]).unwrap();
        d
    }

    #[test]
    fn commit_selected_only_commits_chosen_files_with_auto_message() {
        let d = repo();
        std::fs::write(d.path().join("a.txt"), "changed").unwrap();
        std::fs::write(d.path().join("b.txt"), "new").unwrap();
        let files = changed_files(d.path()).unwrap();
        assert_eq!(files.len(), 2);
        let req = CommitSelectedReq {
            message: String::new(),
            files: vec!["b.txt".into()],
            new_branch: Some("feat/x".into()),
        };
        assert_eq!(commit_selected(d.path(), &req).unwrap(), "Update b.txt");
        assert_eq!(
            git(d.path(), &["branch", "--show-current"]).unwrap().trim(),
            "feat/x"
        );
        let left = changed_files(d.path()).unwrap();
        assert_eq!(
            left,
            vec![ChangedFile {
                path: "a.txt".into(),
                status: " M".into()
            }]
        );
        assert!(
            commit_selected(
                d.path(),
                &CommitSelectedReq {
                    message: "x".into(),
                    files: vec![],
                    new_branch: None
                }
            )
            .is_err()
        );
    }

    #[test]
    fn init_and_publish_to_local_bare_remote() {
        let d = tempfile::tempdir().unwrap();
        init_repo(d.path()).unwrap();
        assert!(d.path().join(".git").exists());
        let src = repo();
        let bare = tempfile::tempdir().unwrap();
        git(bare.path(), &["init", "-q", "--bare"]).unwrap();
        let req = PublishReq {
            repository: bare.path().display().to_string(),
            remote: "origin".into(),
            provider: String::new(),
            name: String::new(),
            public: false,
            protocol: "ssh".into(),
        };
        publish(src.path(), &req).unwrap();
        assert!(
            git(bare.path(), &["log", "--oneline", "main"])
                .unwrap()
                .contains("init")
        );
        assert!(
            publish(
                src.path(),
                &PublishReq {
                    repository: String::new(),
                    remote: String::new(),
                    provider: "gitlab".into(),
                    name: String::new(),
                    public: false,
                    protocol: String::new(),
                }
            )
            .is_err()
        );
    }
    #[test]
    fn remote_url_follows_the_chosen_protocol() {
        assert_eq!(
            remote_url("me/app", "github", "ssh"),
            "git@github.com:me/app.git"
        );
        assert_eq!(
            remote_url("me/app", "gitlab", "https"),
            "https://gitlab.com/me/app.git"
        );
        assert_eq!(
            remote_url("git@github.com:me/app.git", "github", "https"),
            "https://github.com/me/app.git"
        );
        assert_eq!(
            remote_url("https://git.example.com/team/sub/app", "other", "ssh"),
            "git@git.example.com:team/sub/app.git"
        );
        // Left as typed: no protocol, a local path, a shorthand with no known host, ssh:// URLs.
        assert_eq!(remote_url("me/app", "github", ""), "me/app");
        assert_eq!(remote_url("/tmp/bare.git", "other", "ssh"), "/tmp/bare.git");
        assert_eq!(remote_url("me/app", "other", "https"), "me/app");
        assert_eq!(
            remote_url("ssh://git@host:2222/me/app.git", "other", "https"),
            "ssh://git@host:2222/me/app.git"
        );
    }
}
