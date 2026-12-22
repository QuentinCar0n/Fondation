//! Dépôts git d'un projet multi-dépôts ("Repositories in the new worktree") : le dossier
//! du projet contient plusieurs dépôts, et le brouillon choisit ceux sur lesquels le thread travaille.
//!
//! `GET /api/projects/{id}/repositories` : dépôts trouvés à la racine et jusqu'à deux niveaux sous
//! elle (dossiers cachés, `node_modules`, `target` et worktrees Fondation ignorés), triés par chemin.

use std::path::Path;
use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use serde::Serialize;

use crate::CoreRuntime;

const MAX_DEPTH: usize = 2;
const SKIP: &[&str] = &[
    "node_modules",
    "target",
    "build",
    "dist",
    "DerivedData",
    "Pods",
];

pub fn project_repositories_router() -> Router<Arc<CoreRuntime>> {
    Router::new().route(
        "/api/projects/{project_id}/repositories",
        get(api_repositories),
    )
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ProjectRepository {
    pub name: String,
    /// Chemin relatif à la racine du projet ("." pour la racine elle-même).
    pub relative_path: String,
    pub repository_path: String,
}

fn is_repo(dir: &Path) -> bool {
    dir.join(".git").exists()
}

fn walk(root: &Path, dir: &Path, depth: usize, out: &mut Vec<ProjectRepository>) {
    if depth > 0 && is_repo(dir) {
        // Always `/` between folders (`libs/shared`), Windows included: clients show it and the
        // worktree plan counts its depth by `/`.
        let rel = dir
            .strip_prefix(root)
            .map(|p| {
                p.iter()
                    .map(|c| c.to_string_lossy())
                    .collect::<Vec<_>>()
                    .join("/")
            })
            .unwrap_or_default();
        out.push(ProjectRepository {
            name: dir
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default(),
            relative_path: rel,
            repository_path: dir.display().to_string(),
        });
        return;
    }
    if depth >= MAX_DEPTH {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    let mut subdirs: Vec<_> = entries
        .flatten()
        .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
        .filter(|e| {
            let n = e.file_name();
            let n = n.to_string_lossy();
            !n.starts_with('.') && !SKIP.contains(&n.as_ref())
        })
        .map(|e| e.path())
        .collect();
    subdirs.sort();
    for d in subdirs {
        walk(root, &d, depth + 1, out);
    }
}

/// Dépôts du projet : la racine si c'est un dépôt, puis les dépôts imbriqués.
pub fn discover(root: &Path) -> Vec<ProjectRepository> {
    let mut out = Vec::new();
    if is_repo(root) {
        out.push(ProjectRepository {
            name: root
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default(),
            relative_path: ".".into(),
            repository_path: root.display().to_string(),
        });
    }
    walk(root, root, 0, &mut out);
    out
}

async fn api_repositories(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Vec<ProjectRepository>>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or((StatusCode::NOT_FOUND, "project not found".to_string()))?;
    tokio::task::spawn_blocking(move || discover(&root))
        .await
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_nested_repositories_and_skips_noise() {
        let root = tempfile::tempdir().unwrap();
        for d in [
            "api/.git",
            "web/.git",
            "libs/shared/.git",
            "node_modules/x/.git",
            ".hidden/.git",
            "docs",
        ] {
            std::fs::create_dir_all(root.path().join(d)).unwrap();
        }
        let found = discover(root.path());
        let rels: Vec<_> = found.iter().map(|r| r.relative_path.as_str()).collect();
        assert_eq!(rels, vec!["api", "libs/shared", "web"]);
        assert_eq!(found[1].name, "shared");
    }

    #[test]
    fn root_repository_is_listed_first() {
        let root = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(root.path().join(".git")).unwrap();
        std::fs::create_dir_all(root.path().join("sub/.git")).unwrap();
        let rels: Vec<_> = discover(root.path())
            .into_iter()
            .map(|r| r.relative_path)
            .collect();
        assert_eq!(rels, vec![".".to_string(), "sub".to_string()]);
    }
}
