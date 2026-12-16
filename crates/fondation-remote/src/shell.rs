//! Routes du shell T3 (sidebar, palette, menus de thread) :
//!
//! - `GET  /api/shell/projects/{project_id}/content-search?q=&case=&word=&regex=&limit=` :
//!   recherche ⌘⇧F avec "Match case", "Match whole word" et "Use regular expression".
//! - `POST /api/shell/threads/{thread_id}/move` `{ "project_id": "..." }` : "Move to project…".
//! - `POST /api/shell/threads/{thread_id}/turn-into-project` : "Turn into project" (le dossier
//!   du worktree du thread devient un projet, puis le thread y est rattaché).

use std::path::Path;
use std::process::Command;
use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, ContentSearchMatch, OrchestrationCommand};
use serde::{Deserialize, Serialize};

use crate::{FondationRuntime, now_ms};

type ApiError = (StatusCode, String);

pub fn shell_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route(
            "/api/shell/projects/{project_id}/content-search",
            get(api_content_search),
        )
        .route("/api/shell/threads/{thread_id}/move", post(api_move_thread))
        .route(
            "/api/shell/threads/{thread_id}/turn-into-project",
            post(api_turn_into_project),
        )
        .with_state(rt)
}

// ── ⌘⇧F ──

#[derive(Debug, Deserialize)]
pub struct ContentSearchQuery {
    pub q: String,
    #[serde(default)]
    pub case: Option<String>,
    #[serde(default)]
    pub word: Option<String>,
    #[serde(default)]
    pub regex: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
}

fn flag(v: &Option<String>) -> bool {
    matches!(v.as_deref(), Some("1") | Some("true"))
}

/// Recherche dans les fichiers suivis (ou non ignorés) du dépôt avec `git grep`.
/// Erreur `Err(message)` si l'expression régulière est invalide.
pub fn content_search(
    root: &Path,
    q: &str,
    match_case: bool,
    whole_word: bool,
    regex: bool,
    limit: usize,
) -> Result<Vec<ContentSearchMatch>, String> {
    if q.trim().is_empty() {
        return Ok(vec![]);
    }
    let mut cmd = Command::new("git");
    cmd.arg("-C").arg(root).args([
        "grep",
        "-n",
        "-I",
        "--no-color",
        "--untracked",
        "--max-count=20",
    ]);
    if !match_case {
        cmd.arg("-i");
    }
    if whole_word {
        cmd.arg("-w");
    }
    cmd.arg(if regex { "-E" } else { "-F" });
    cmd.arg("-e").arg(q);
    let out = cmd.output().map_err(|e| e.to_string())?;
    // git grep : 0 = trouvé, 1 = rien, 128 = erreur (regex invalide, pas un dépôt).
    match out.status.code() {
        Some(0) => {}
        Some(1) => return Ok(vec![]),
        _ => {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return Err(if err.is_empty() {
                "Search failed".into()
            } else {
                err
            });
        }
    }
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let mut p = line.splitn(3, ':');
            let (path, ln, txt) = (p.next()?, p.next()?, p.next()?);
            Some(ContentSearchMatch {
                path: path.to_string(),
                line_number: ln.parse().ok()?,
                line_text: txt.trim().chars().take(200).collect(),
            })
        })
        .take(limit)
        .collect())
}

async fn api_content_search(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<ContentSearchQuery>,
) -> Result<Json<Vec<ContentSearchMatch>>, ApiError> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".to_string()))?;
    let limit = q.limit.unwrap_or(200).min(2000);
    tokio::task::spawn_blocking(move || {
        content_search(
            &root,
            &q.q,
            flag(&q.case),
            flag(&q.word),
            flag(&q.regex),
            limit,
        )
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map(Json)
    .map_err(|e| (StatusCode::BAD_REQUEST, e))
}

// ── Move to project… / Turn into project ──

#[derive(Debug, Deserialize)]
pub struct MoveBody {
    pub project_id: String,
}

#[derive(Debug, Serialize)]
pub struct MoveResult {
    pub thread_id: String,
    pub project_id: String,
}

/// A move the bot rules refuse is a policy refusal (409, like Turn into project and the
/// handoff); any other dispatch error stays a bad request.
fn move_refusal_status(error: &str) -> StatusCode {
    use fondation_orchestrator::OrchestratorError as E;
    let policy = [E::BotHomeThreadMove, E::MoveIntoBotProject].map(|e| e.to_string());
    if policy.iter().any(|m| m == error) {
        StatusCode::CONFLICT
    } else {
        StatusCode::BAD_REQUEST
    }
}

fn move_thread(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    project_id: &str,
) -> Result<(), ApiError> {
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let t = st
        .threads
        .get(thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".to_string()))?;
    // T3 : "Move to project…" est désactivé pendant un tour.
    if !matches!(
        t.run_state,
        fondation_protocol::RunState::Idle
            | fondation_protocol::RunState::Cancelled { .. }
            | fondation_protocol::RunState::Completed { .. }
            | fondation_protocol::RunState::Failed { .. }
    ) {
        return Err((
            StatusCode::CONFLICT,
            "Stop the thread before moving it.".into(),
        ));
    }
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("mv_{thread_id}_{project_id}_{}", now_ms()),
        command: OrchestrationCommand::UpdateThread {
            thread_id: thread_id.to_string(),
            title: None,
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: Some(project_id.to_string()),
        },
    })
    .map_err(|e| (move_refusal_status(&e), e))?;
    // L'index des emplacements (cwd des threads) est reconstruit au prochain accès.
    *rt.locations.lock() = None;
    Ok(())
}

async fn api_move_thread(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<MoveBody>,
) -> Result<Json<MoveResult>, ApiError> {
    move_thread(&rt, &thread_id, &body.project_id)?;
    Ok(Json(MoveResult {
        thread_id,
        project_id: body.project_id,
    }))
}

async fn api_turn_into_project(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<MoveResult>, ApiError> {
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let t = st
        .threads
        .get(&thread_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "thread not found".to_string()))?;
    // Checked before a project is created for its folder (`UpdateThread` refuses it as well).
    if fondation_orchestrator::is_bot_home_thread(t) {
        return Err((
            StatusCode::CONFLICT,
            fondation_orchestrator::OrchestratorError::BotHomeThreadMove.to_string(),
        ));
    }
    let folder = t
        .worktree_path
        .clone()
        .filter(|p| !p.is_empty())
        .ok_or_else(|| {
            (
                StatusCode::BAD_REQUEST,
                "This thread has no folder of its own to turn into a project.".to_string(),
            )
        })?;
    // Projet déjà enregistré pour ce dossier : on y rattache simplement le thread.
    let existing = st
        .projects
        .values()
        .find(|p| p.root_path == folder)
        .map(|p| p.id.clone());
    let pid = match existing {
        Some(p) => p,
        None => {
            let pid = format!("prj_{}", uuid::Uuid::now_v7().simple());
            let name = Path::new(&folder)
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| folder.clone());
            rt.dispatch(CommandEnvelope {
                idempotency_key: format!("tip_{pid}"),
                command: OrchestrationCommand::CreateProject {
                    project_id: pid.clone(),
                    name,
                    root_path: folder,
                },
            })
            .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
            pid
        }
    };
    move_thread(&rt, &thread_id, &pid)?;
    Ok(Json(MoveResult {
        thread_id,
        project_id: pid,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Body, to_bytes};
    use axum::http::Request;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use serde_json::{Value, json};
    use tower::ServiceExt;

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .unwrap()
            .status
            .success();
        assert!(ok, "git {args:?}");
    }

    async fn call(
        app: Router,
        method: &str,
        uri: &str,
        body: Option<Value>,
    ) -> (StatusCode, Value) {
        let mut req = Request::builder().method(method).uri(uri);
        let body = match body {
            Some(b) => {
                req = req.header("content-type", "application/json");
                Body::from(b.to_string())
            }
            None => Body::empty(),
        };
        let resp = app.oneshot(req.body(body).unwrap()).await.unwrap();
        let status = resp.status();
        let bytes = to_bytes(resp.into_body(), 4 << 20).await.unwrap();
        let v = serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&bytes).to_string()));
        (status, v)
    }

    #[test]
    fn content_search_honours_case_word_and_regex() {
        let d = tempfile::tempdir().unwrap();
        git(d.path(), &["init", "-q"]);
        std::fs::write(
            d.path().join("a.txt"),
            "Hello world\nhello there\nhelloworld\n",
        )
        .unwrap();
        let r = content_search(d.path(), "hello", false, false, false, 50).unwrap();
        assert_eq!(r.len(), 3);
        let r = content_search(d.path(), "hello", true, false, false, 50).unwrap();
        assert_eq!(r.len(), 2);
        let r = content_search(d.path(), "hello", false, true, false, 50).unwrap();
        assert_eq!(
            r.iter().map(|m| m.line_number).collect::<Vec<_>>(),
            vec![1, 2]
        );
        let r = content_search(d.path(), "^h.*e$", true, false, true, 50).unwrap();
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].line_text, "hello there");
        assert!(content_search(d.path(), "(", false, false, true, 50).is_err());
        assert!(
            content_search(d.path(), "zzz", false, false, false, 50)
                .unwrap()
                .is_empty()
        );
    }

    #[tokio::test]
    async fn move_and_turn_into_project_routes() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        let rt = FondationRuntime::new(id, store, assets, reg, 0);
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        git(a.path(), &["init", "-q"]);
        std::fs::write(a.path().join("x.rs"), "fn needle() {}\n").unwrap();
        for (pid, root) in [("prj_a", a.path()), ("prj_b", b.path())] {
            rt.dispatch(CommandEnvelope {
                idempotency_key: format!("cp_{pid}"),
                command: OrchestrationCommand::CreateProject {
                    project_id: pid.into(),
                    name: pid.into(),
                    root_path: root.to_string_lossy().into(),
                },
            })
            .unwrap();
        }
        rt.dispatch(CommandEnvelope {
            idempotency_key: "ct".into(),
            command: OrchestrationCommand::CreateThread {
                thread_id: "thr_1".into(),
                project_id: "prj_a".into(),
                title: "T".into(),
                provider_instance_id: "claude-default".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        })
        .unwrap();
        let app = shell_router(Arc::clone(&rt));

        let (s, v) = call(
            app.clone(),
            "GET",
            "/api/shell/projects/prj_a/content-search?q=NEEDLE&case=0",
            None,
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v.as_array().unwrap().len(), 1);
        let (s, v) = call(
            app.clone(),
            "GET",
            "/api/shell/projects/prj_a/content-search?q=NEEDLE&case=1",
            None,
        )
        .await;
        assert_eq!(s, StatusCode::OK);
        assert!(v.as_array().unwrap().is_empty());
        let (s, _) = call(
            app.clone(),
            "GET",
            "/api/shell/projects/prj_a/content-search?q=(&regex=1",
            None,
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);

        let (s, v) = call(
            app.clone(),
            "POST",
            "/api/shell/threads/thr_1/move",
            Some(json!({"project_id": "prj_b"})),
        )
        .await;
        assert_eq!(s, StatusCode::OK, "{v}");
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(st.threads["thr_1"].project_id, "prj_b");
        assert_eq!(rt.resolve_thread_cwd("thr_1").unwrap(), b.path());

        let (s, _) = call(
            app.clone(),
            "POST",
            "/api/shell/threads/thr_1/move",
            Some(json!({"project_id": "prj_zzz"})),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
        let (s, _) = call(
            app.clone(),
            "POST",
            "/api/shell/threads/nope/move",
            Some(json!({"project_id": "prj_a"})),
        )
        .await;
        assert_eq!(s, StatusCode::NOT_FOUND);
        // Sans worktree propre, "Turn into project" est refusé.
        let (s, _) = call(
            app.clone(),
            "POST",
            "/api/shell/threads/thr_1/turn-into-project",
            None,
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
    }
}
