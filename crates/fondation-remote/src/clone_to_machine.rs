//! "Add to another machine" (AddProjectToMachineDialog) : le client clone le projet sur
//! une autre machine (`/api/sources/clone` du démon distant), puis y recopie les fichiers locaux que
//! git ne suit pas et que l'utilisateur a cochés.
//!
//! - `GET  /api/projects/{id}/clone-source?query=` : URL du remote (SSH et HTTPS) et fichiers
//!   ignorés de la source, avec leur taille.
//! - `POST /api/projects/{id}/ignored-files/read` : contenu (base64) des fichiers cochés.
//! - `POST /api/projects/{id}/ignored-files/write` : écrit ces fichiers dans le projet cible.
//! - `GET  /api/project-repositories` : repository of each project (git top level and origin URL),
//!   read by the iOS chat list to group projects by repository.
//!
//! Les chemins restent confinés à la racine du projet (pas de chemin absolu ni de `..`) et chaque
//! fichier copié pèse au plus 1 Mo (au-delà la ligne est marquée "Over 1 MB").

use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

/// Taille maximale d'un fichier copié.
pub const MAX_COPY_BYTES: u64 = 1024 * 1024;
/// Nombre maximal de fichiers ignorés listés.
const MAX_LISTED: usize = 500;

pub fn clone_to_machine_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route(
            "/api/projects/{project_id}/clone-source",
            get(api_clone_source),
        )
        .route(
            "/api/projects/{project_id}/ignored-files/read",
            post(api_read_files),
        )
        .route(
            "/api/projects/{project_id}/ignored-files/write",
            post(api_write_files),
        )
        .route("/api/project-repositories", get(api_project_repositories))
}

/// Repository of a project: the git top level that holds its folder and the origin URL. Both are
/// `None` for a folder outside git.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ProjectRepository {
    pub project_id: String,
    pub repo_root: Option<String>,
    pub remote_url: Option<String>,
}

/// Repository of the folder `root`, read with git.
pub fn project_repository(project_id: &str, root: &Path) -> ProjectRepository {
    let top = git_out(root, &["rev-parse", "--show-toplevel"]).filter(|s| !s.is_empty());
    let remote = top
        .as_ref()
        .and_then(|_| git_out(root, &["remote", "get-url", "origin"]))
        .filter(|s| !s.is_empty());
    ProjectRepository {
        project_id: project_id.to_string(),
        repo_root: top,
        remote_url: remote,
    }
}

async fn api_project_repositories(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<ProjectRepository>>, ApiErr> {
    let projects = rt
        .store
        .list_projects()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    tokio::task::spawn_blocking(move || {
        projects
            .iter()
            .map(|p| project_repository(&p.id, Path::new(&p.root_path)))
            .collect::<Vec<_>>()
    })
    .await
    .map(Json)
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

type ApiErr = (StatusCode, String);

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct IgnoredFile {
    pub path: String,
    pub size: u64,
}

#[derive(Debug, Serialize)]
pub struct CloneSource {
    pub root_path: String,
    pub remote_url: Option<String>,
    pub ssh_url: Option<String>,
    pub https_url: Option<String>,
    pub files: Vec<IgnoredFile>,
    pub total: usize,
}

#[derive(Deserialize)]
pub struct SourceQuery {
    #[serde(default)]
    query: String,
}

#[derive(Deserialize)]
pub struct ReadReq {
    paths: Vec<String>,
}

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct FileContent {
    pub path: String,
    pub content_b64: String,
}

#[derive(Deserialize)]
pub struct WriteReq {
    files: Vec<FileContent>,
}

fn root_of(rt: &FondationRuntime, project_id: &str) -> Result<PathBuf, ApiErr> {
    rt.resolve_project_root(project_id)
        .ok_or((StatusCode::NOT_FOUND, "project not found".into()))
}

fn git_out(root: &Path, args: &[&str]) -> Option<String> {
    fondation_git::git_output(root, args).ok()
}

/// Forme SSH et HTTPS d'une URL de remote GitHub/GitLab (`git@host:o/r.git` ou `https://host/o/r`).
pub fn remote_forms(url: &str) -> (Option<String>, Option<String>) {
    let u = url.trim();
    if let Some(rest) = u.strip_prefix("git@")
        && let Some((host, path)) = rest.split_once(':')
    {
        return (Some(u.to_string()), Some(format!("https://{host}/{path}")));
    }
    if let Some(rest) = u.strip_prefix("https://")
        && let Some((host, path)) = rest.split_once('/')
    {
        let path = if path.ends_with(".git") {
            path.to_string()
        } else {
            format!("{path}.git")
        };
        return (Some(format!("git@{host}:{path}")), Some(u.to_string()));
    }
    (None, None)
}

/// Chemin relatif sûr sous `root` : refuse absolu, `..` et préfixes, et sous Windows un lien
/// vers un partage réseau (jamais ouvert).
pub fn confined(root: &Path, rel: &str) -> Option<PathBuf> {
    let p = Path::new(rel);
    if rel.is_empty() || p.is_absolute() {
        return None;
    }
    if p.components().any(|c| !matches!(c, Component::Normal(_))) {
        return None;
    }
    let p = root.join(p);
    fondation_platform::drive_path::check(&p, &[root.to_path_buf()]).ok()?;
    Some(p)
}

/// Sous Windows, celles du lien lui-même : sa cible peut être sur un partage.
fn listed_metadata(p: &Path) -> std::io::Result<std::fs::Metadata> {
    if cfg!(windows) {
        std::fs::symlink_metadata(p)
    } else {
        std::fs::metadata(p)
    }
}

/// Fichiers ignorés par git (hors `.git`), filtrés par `query` (sans casse), triés par chemin.
pub fn ignored_files(root: &Path, query: &str) -> (Vec<IgnoredFile>, usize) {
    let raw = git_out(
        root,
        &["ls-files", "--others", "--ignored", "--exclude-standard"],
    )
    .unwrap_or_default();
    let q = query.trim().to_lowercase();
    let mut all: Vec<IgnoredFile> = raw
        .lines()
        .filter(|l| !l.is_empty())
        .filter(|l| q.is_empty() || l.to_lowercase().contains(&q))
        .map(|l| IgnoredFile {
            path: l.to_string(),
            size: listed_metadata(&root.join(l)).map(|m| m.len()).unwrap_or(0),
        })
        .collect();
    all.sort_by(|a, b| a.path.cmp(&b.path));
    let total = all.len();
    all.truncate(MAX_LISTED);
    (all, total)
}

async fn api_clone_source(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<SourceQuery>,
) -> Result<Json<CloneSource>, ApiErr> {
    let root = root_of(&rt, &project_id)?;
    tokio::task::spawn_blocking(move || {
        let remote = git_out(&root, &["remote", "get-url", "origin"]).filter(|s| !s.is_empty());
        let (ssh, https) = remote.as_deref().map(remote_forms).unwrap_or((None, None));
        let (files, total) = ignored_files(&root, &q.query);
        CloneSource {
            root_path: root.display().to_string(),
            remote_url: remote,
            ssh_url: ssh,
            https_url: https,
            files,
            total,
        }
    })
    .await
    .map(Json)
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_read_files(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<ReadReq>,
) -> Result<Json<Vec<FileContent>>, ApiErr> {
    let root = root_of(&rt, &project_id)?;
    let mut out = Vec::new();
    for rel in req.paths {
        let p =
            confined(&root, &rel).ok_or((StatusCode::BAD_REQUEST, format!("bad path: {rel}")))?;
        let len = std::fs::metadata(&p)
            .map_err(|e| (StatusCode::NOT_FOUND, format!("{rel}: {e}")))?
            .len();
        if len > MAX_COPY_BYTES {
            return Err((StatusCode::PAYLOAD_TOO_LARGE, format!("{rel}: over 1 MB")));
        }
        let bytes =
            std::fs::read(&p).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        out.push(FileContent {
            path: rel,
            content_b64: base64::engine::general_purpose::STANDARD.encode(bytes),
        });
    }
    Ok(Json(out))
}

async fn api_write_files(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(req): Json<WriteReq>,
) -> Result<Json<serde_json::Value>, ApiErr> {
    let root = root_of(&rt, &project_id)?;
    let n = write_files(&root, &req.files).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(serde_json::json!({ "written": n })))
}

/// Écrit les fichiers sous `root` (dossiers créés au besoin) ; tout ou rien sur la validation.
pub fn write_files(root: &Path, files: &[FileContent]) -> Result<usize, String> {
    let mut decoded = Vec::new();
    for f in files {
        let p = confined(root, &f.path).ok_or(format!("bad path: {}", f.path))?;
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(&f.content_b64)
            .map_err(|e| format!("{}: {e}", f.path))?;
        if bytes.len() as u64 > MAX_COPY_BYTES {
            return Err(format!("{}: over 1 MB", f.path));
        }
        decoded.push((p, bytes));
    }
    for (p, bytes) in &decoded {
        if let Some(dir) = p.parent() {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        std::fs::write(p, bytes).map_err(|e| e.to_string())?;
    }
    Ok(decoded.len())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    #[test]
    fn remote_forms_convert_both_ways() {
        assert_eq!(
            remote_forms("git@github.com:o/r.git"),
            (
                Some("git@github.com:o/r.git".into()),
                Some("https://github.com/o/r.git".into())
            )
        );
        assert_eq!(
            remote_forms("https://github.com/o/r"),
            (
                Some("git@github.com:o/r.git".into()),
                Some("https://github.com/o/r".into())
            )
        );
        assert_eq!(remote_forms("/local/path"), (None, None));
    }

    #[test]
    fn project_repository_reads_top_level_and_origin() {
        let repo = tempfile::tempdir().unwrap();
        let git = |args: &[&str]| {
            assert!(
                Command::new("git")
                    .arg("-C")
                    .arg(repo.path())
                    .args(args)
                    .status()
                    .unwrap()
                    .success()
            )
        };
        git(&["init", "-q"]);
        git(&["remote", "add", "origin", "git@github.com:o/r.git"]);
        let sub = repo.path().join("apps/web");
        std::fs::create_dir_all(&sub).unwrap();
        let r = project_repository("p1", &sub);
        let top = std::fs::canonicalize(repo.path()).unwrap();
        assert_eq!(r.project_id, "p1");
        assert_eq!(
            r.repo_root.map(|p| std::fs::canonicalize(p).unwrap()),
            Some(top)
        );
        assert_eq!(r.remote_url.as_deref(), Some("git@github.com:o/r.git"));

        let plain = tempfile::tempdir().unwrap();
        let none = project_repository("p2", plain.path());
        assert_eq!(none.repo_root, None);
        assert_eq!(none.remote_url, None);
    }

    #[test]
    fn confined_rejects_escapes() {
        let root = &std::env::temp_dir().join("x");
        assert!(confined(root, "../etc/passwd").is_none());
        assert!(confined(root, "/etc/passwd").is_none());
        assert!(confined(root, "a/./b").is_some());
        assert!(confined(root, "a/../../b").is_none());
        assert_eq!(confined(root, ".env"), Some(root.join(".env")));
    }

    #[test]
    fn lists_ignored_files_and_round_trips_copy() {
        let src = tempfile::tempdir().unwrap();
        let ok = |args: &[&str]| {
            assert!(
                Command::new("git")
                    .arg("-C")
                    .arg(src.path())
                    .args(args)
                    .status()
                    .unwrap()
                    .success()
            )
        };
        ok(&["init", "-q"]);
        std::fs::write(src.path().join(".gitignore"), ".env\nlocal/\n").unwrap();
        std::fs::write(src.path().join(".env"), "TOKEN=x").unwrap();
        std::fs::create_dir(src.path().join("local")).unwrap();
        std::fs::write(src.path().join("local/notes.txt"), "hi").unwrap();
        std::fs::write(src.path().join("tracked.txt"), "t").unwrap();

        let (files, total) = ignored_files(src.path(), "");
        assert_eq!(total, 2);
        assert_eq!(
            files.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(),
            vec![".env", "local/notes.txt"]
        );
        assert_eq!(files[0].size, 7);
        assert_eq!(ignored_files(src.path(), "NOTES").0.len(), 1);

        let dst = tempfile::tempdir().unwrap();
        let payload = vec![FileContent {
            path: "local/notes.txt".into(),
            content_b64: base64::engine::general_purpose::STANDARD.encode("hi"),
        }];
        assert_eq!(write_files(dst.path(), &payload), Ok(1));
        assert_eq!(
            std::fs::read_to_string(dst.path().join("local/notes.txt")).unwrap(),
            "hi"
        );
        let bad = vec![FileContent {
            path: "../x".into(),
            content_b64: String::new(),
        }];
        assert!(write_files(dst.path(), &bad).is_err());
    }
}
