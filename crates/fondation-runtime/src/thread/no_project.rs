//! Threads without a project.
//!
//! Lets a thread start on a machine without any project. Fondation keeps `project_id` as a
//! plain string everywhere, so a project-less thread belongs to one built-in, hidden project
//! (`prj_no_project`, shown as "No project" by the clients) whose folder is a scratch directory.
//! Threads of real projects are untouched.
//!
//! - `POST /api/shell/no-project`: creates the built-in project on first use (idempotent) and
//!   returns `{ "project_id", "name", "root_path" }`.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use serde::Serialize;

use crate::CoreRuntime;

/// Id of the built-in project that holds threads without a project.
pub const NO_PROJECT_ID: &str = "prj_no_project";
/// Label the clients show for it.
pub const NO_PROJECT_NAME: &str = "No project";

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct NoProject {
    pub project_id: String,
    pub name: String,
    pub root_path: String,
}

/// Scratch folder used as the working directory of project-less threads.
/// `FONDATION_NO_PROJECT_DIR` overrides the default `~/.fondation/no-project`.
pub fn default_root() -> PathBuf {
    if let Ok(p) = std::env::var("FONDATION_NO_PROJECT_DIR")
        && !p.trim().is_empty()
    {
        return PathBuf::from(p);
    }
    // Unix: as always, a HOME that is not UTF-8 falls back to /tmp.
    #[cfg(not(windows))]
    let home = PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| "/tmp".into()));
    #[cfg(windows)]
    let home = fondation_platform::paths::home_dir_or("/tmp");
    home.join(".fondation").join("no-project")
}

/// Returns the built-in project, creating it (and its folder) the first time.
pub fn ensure_no_project(rt: &Arc<CoreRuntime>, root: &Path) -> Result<NoProject, String> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    if let Some(p) = state.projects.get(NO_PROJECT_ID) {
        // The scratch folder may have been deleted since the project was created: a thread
        // started there would then fail to spawn its agent, so put the folder back.
        std::fs::create_dir_all(&p.root_path)
            .map_err(|e| format!("could not create {}: {e}", p.root_path))?;
        return Ok(NoProject {
            project_id: p.id.clone(),
            name: NO_PROJECT_NAME.into(),
            root_path: p.root_path.clone(),
        });
    }
    std::fs::create_dir_all(root)
        .map_err(|e| format!("could not create {}: {e}", root.display()))?;
    let root_path = root.to_string_lossy().to_string();
    rt.dispatch(CommandEnvelope {
        idempotency_key: "no_project_create".into(),
        command: OrchestrationCommand::CreateProject {
            project_id: NO_PROJECT_ID.into(),
            name: NO_PROJECT_NAME.into(),
            root_path: root_path.clone(),
        },
    })?;
    Ok(NoProject {
        project_id: NO_PROJECT_ID.into(),
        name: NO_PROJECT_NAME.into(),
        root_path,
    })
}

async fn api_no_project(
    State(rt): State<Arc<CoreRuntime>>,
) -> Result<Json<NoProject>, (StatusCode, String)> {
    ensure_no_project(&rt, &default_root())
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))
}

pub fn no_project_router(rt: Arc<CoreRuntime>) -> Router {
    Router::new()
        .route("/api/shell/no-project", post(api_no_project))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;

    fn runtime(dir: &Path) -> Arc<CoreRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        Arc::new(CoreRuntime::new(
            id,
            store,
            assets,
            Arc::new(ProviderRegistry::default()),
            0,
        ))
    }

    fn create_thread(rt: &Arc<CoreRuntime>, tid: &str, pid: &str) -> Result<(), String> {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.into(),
                project_id: pid.into(),
                title: "New thread".into(),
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
        .map(|_| ())
    }

    #[test]
    fn no_project_is_created_once_and_holds_threads() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let root = dir.path().join("scratch").join("no-project");

        let a = ensure_no_project(&rt, &root).unwrap();
        assert_eq!(a.project_id, NO_PROJECT_ID);
        assert_eq!(a.name, "No project");
        assert!(root.is_dir(), "scratch folder created");
        // Idempotent: a second call returns the same project, without a second CreateProject.
        let b = ensure_no_project(&rt, &dir.path().join("elsewhere")).unwrap();
        assert_eq!(a, b);
        let state = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            state
                .projects
                .values()
                .filter(|p| p.id == NO_PROJECT_ID)
                .count(),
            1
        );

        // A project-less thread starts in the built-in project.
        create_thread(&rt, "thr_np", NO_PROJECT_ID).unwrap();
        let state = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            state.threads.get("thr_np").unwrap().project_id,
            NO_PROJECT_ID
        );
    }

    #[test]
    fn project_threads_keep_working_next_to_project_less_ones() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let repo = tempfile::tempdir().unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: "cp_real".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj_real".into(),
                name: "real".into(),
                root_path: repo.path().to_string_lossy().into(),
            },
        })
        .unwrap();
        create_thread(&rt, "thr_real", "prj_real").unwrap();
        ensure_no_project(&rt, &dir.path().join("np")).unwrap();
        create_thread(&rt, "thr_np", NO_PROJECT_ID).unwrap();
        let state = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            state.threads.get("thr_real").unwrap().project_id,
            "prj_real"
        );
        assert_eq!(
            state.threads.get("thr_np").unwrap().project_id,
            NO_PROJECT_ID
        );
        assert_eq!(state.projects.len(), 2);
        // Unknown projects are still refused.
        assert!(create_thread(&rt, "thr_bad", "prj_missing").is_err());
    }

    #[test]
    fn deleted_scratch_folder_is_recreated() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let root = dir.path().join("np");
        ensure_no_project(&rt, &root).unwrap();
        std::fs::remove_dir_all(&root).unwrap();
        let again = ensure_no_project(&rt, &dir.path().join("elsewhere")).unwrap();
        assert_eq!(again.root_path, root.to_string_lossy());
        assert!(root.is_dir(), "scratch folder recreated");
    }

    #[test]
    fn unusable_scratch_folder_reports_the_path() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        // A file where the folder should be: create_dir_all fails.
        let blocker = dir.path().join("blocker");
        std::fs::write(&blocker, b"x").unwrap();
        let err = ensure_no_project(&rt, &blocker.join("np")).unwrap_err();
        assert!(err.contains("could not create"), "{err}");
        assert!(
            rt.store
                .load_orchestrator_state()
                .unwrap()
                .projects
                .is_empty()
        );
    }

    #[tokio::test]
    async fn route_returns_the_built_in_project() {
        use axum::body::{Body, to_bytes};
        use axum::http::Request;
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        // Create it first with a temp root so the route never touches $HOME.
        ensure_no_project(&rt, &dir.path().join("np")).unwrap();
        let app = no_project_router(Arc::clone(&rt));
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/shell/no-project")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let v: serde_json::Value =
            serde_json::from_slice(&to_bytes(resp.into_body(), 1 << 16).await.unwrap()).unwrap();
        assert_eq!(v["project_id"], NO_PROJECT_ID);
        assert_eq!(v["name"], "No project");
    }
}
