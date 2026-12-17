//! Routes de résolution des conflits de merge et de rebase d'un fil (`fondation_git::conflicts`).
//!
//! Le dossier visé est celui du fil : son worktree s'il en a un, sinon la racine du projet.
//!
//! - `GET  /api/threads/{id}/conflicts` : opération en cours, libellés ours/theirs, étape du
//!   rebase, fichiers (résolus ou non), `can_continue`.
//! - `GET  /api/threads/{id}/conflicts/file?path=` : étages base/ours/theirs, contenu sur
//!   disque et blocs `merge-file --diff3`.
//! - `POST /api/threads/{id}/conflicts/resolve` : `{ path, side? | choices?+custom? | content? |
//!   mark_only?, force? }` ; 409 si le fichier garde des marqueurs.
//! - `POST /api/threads/{id}/conflicts/continue` et `/abort`.
//! - `POST /api/threads/{id}/conflicts/start` `{ operation: "merge"|"rebase", reference }`.

use std::path::PathBuf;
use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_git::GitError;
use fondation_git::conflicts::{
    self, ConflictActionResult, ConflictFileDetail, ConflictState, ResolveRequest,
};
use serde::Deserialize;

use crate::FondationRuntime;

type ApiErr = (StatusCode, String);

pub fn merge_conflicts_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/threads/{thread_id}/conflicts", get(api_state))
        .route("/api/threads/{thread_id}/conflicts/file", get(api_file))
        .route(
            "/api/threads/{thread_id}/conflicts/resolve",
            post(api_resolve),
        )
        .route(
            "/api/threads/{thread_id}/conflicts/continue",
            post(api_continue),
        )
        .route("/api/threads/{thread_id}/conflicts/abort", post(api_abort))
        .route("/api/threads/{thread_id}/conflicts/start", post(api_start))
}

/// HTTP status of a git failure: a bad ref or path is the caller's (4xx), not a server fault.
pub(crate) fn git_error_status(e: GitError) -> ApiErr {
    let code = match &e {
        GitError::Conflict(_) => StatusCode::CONFLICT,
        GitError::PathEscape(_) | GitError::Repo(_) => StatusCode::BAD_REQUEST,
        GitError::Command(_) => StatusCode::UNPROCESSABLE_ENTITY,
        _ => StatusCode::INTERNAL_SERVER_ERROR,
    };
    (code, e.to_string())
}

fn cwd(rt: &FondationRuntime, thread_id: &str) -> Result<PathBuf, ApiErr> {
    rt.resolve_thread_cwd(thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".into()))
}

async fn blocking<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, GitError> + Send + 'static,
) -> Result<Json<T>, ApiErr> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map(Json)
        .map_err(git_error_status)
}

async fn api_state(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<ConflictState>, ApiErr> {
    let dir = cwd(&rt, &thread_id)?;
    blocking(move || conflicts::conflict_state(&dir)).await
}

#[derive(Deserialize)]
struct FileQuery {
    path: String,
}

async fn api_file(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Query(q): Query<FileQuery>,
) -> Result<Json<ConflictFileDetail>, ApiErr> {
    let dir = cwd(&rt, &thread_id)?;
    blocking(move || conflicts::conflict_file(&dir, &q.path)).await
}

async fn api_resolve(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<ResolveRequest>,
) -> Result<Json<ConflictState>, ApiErr> {
    let dir = cwd(&rt, &thread_id)?;
    blocking(move || conflicts::resolve(&dir, &req)).await
}

async fn api_continue(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<ConflictActionResult>, ApiErr> {
    let dir = cwd(&rt, &thread_id)?;
    blocking(move || conflicts::continue_operation(&dir)).await
}

async fn api_abort(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<ConflictActionResult>, ApiErr> {
    let dir = cwd(&rt, &thread_id)?;
    blocking(move || conflicts::abort_operation(&dir)).await
}

#[derive(Deserialize)]
struct StartReq {
    operation: String,
    reference: String,
}

async fn api_start(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(req): Json<StartReq>,
) -> Result<Json<ConflictActionResult>, ApiErr> {
    let dir = cwd(&rt, &thread_id)?;
    blocking(move || conflicts::start_operation(&dir, &req.operation, &req.reference)).await
}
