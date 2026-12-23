//! "Change project folder" / "Choose folder" (`MissingWorkspaceCard` then the
//! `ThreadWorkspaceFolder` screen, command `moveThreadWorkspace` with a `directory` or
//! `project-directory` target).
//!
//! `POST /api/threads/{id}/workspace-folder` `{ mode, path }`:
//! - `project-directory`: the thread's project now lives in `path` (every thread of the project
//!   follows).
//! - `directory`: the thread works in `path` (its worktree folder); the branch is the folder's
//!   current git branch when it is a repository, else the thread keeps its branch.
//!
//! The folder comes from the remote folder browser (`GET /api/sources/browse`). It must be an
//! existing absolute folder (or `~/...`) with no hidden component: the route never creates,
//! moves or reads anything in it, it only records the path.

use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use serde::{Deserialize, Serialize};

use crate::CoreRuntime;

type ApiError = (StatusCode, String);

#[derive(Debug, Deserialize)]
pub struct WorkspaceFolderBody {
    pub mode: String,
    pub path: String,
}

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorkspaceFolderResult {
    pub mode: String,
    pub path: String,
}

fn home_dir() -> PathBuf {
    fondation_platform::paths::home_dir_or("/")
}

/// Resolves `~`, rejects relative paths, hidden components and missing folders. Windows: a
/// share or a device outside `known` (the folders of the projects) is refused unopened.
pub fn validate_folder(raw: &str, home: &Path, known: &[PathBuf]) -> Result<PathBuf, ApiError> {
    let raw = raw.trim();
    let p = if raw == "~" {
        home.to_path_buf()
    } else if let Some(rest) = fondation_platform::paths::strip_home_prefix(raw) {
        home.join(rest)
    } else {
        PathBuf::from(raw)
    };
    if !p.is_absolute() {
        return Err((StatusCode::BAD_REQUEST, "Choose an absolute folder.".into()));
    }
    let mut known = known.to_vec();
    known.push(home.to_path_buf());
    fondation_platform::drive_path::check(&p, &known).map_err(|e| {
        (
            StatusCode::BAD_REQUEST,
            format!("This folder cannot be used: {raw} ({e})"),
        )
    })?;
    let canon = p.canonicalize().map_err(|_| {
        (
            StatusCode::BAD_REQUEST,
            format!("This folder does not exist: {raw}"),
        )
    })?;
    if !canon.is_dir() {
        return Err((StatusCode::BAD_REQUEST, format!("Not a folder: {raw}")));
    }
    let hidden = canon
        .components()
        .any(|c| matches!(c, Component::Normal(n) if n.to_string_lossy().starts_with('.')));
    if hidden {
        return Err((
            StatusCode::BAD_REQUEST,
            "Hidden folders cannot be a workspace.".into(),
        ));
    }
    Ok(canon)
}

fn git_branch(dir: &Path) -> Option<String> {
    let out = fondation_git::git_command(dir)
        .args(["rev-parse", "--abbrev-ref", "HEAD"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let b = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!b.is_empty()).then_some(b)
}

pub fn change_folder(
    rt: &Arc<CoreRuntime>,
    thread_id: &str,
    body: &WorkspaceFolderBody,
    home: &Path,
) -> Result<WorkspaceFolderResult, ApiError> {
    let folder = validate_folder(&body.path, home, &rt.known_folders())?;
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let thread = state.threads.get(thread_id).cloned().ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))?;
    let path = folder.to_string_lossy().to_string();
    let command = match body.mode.as_str() {
        "project-directory" => OrchestrationCommand::UpdateProject {
            project_id: thread.project_id.clone(),
            name: None,
            default_branch: None,
            default_provider_instance_id: None,
            default_runtime_mode: None,
            setup_script: None,
            auto_pull: None,
            root_path: Some(path.clone()),
        },
        "directory" => OrchestrationCommand::WorktreeBound {
            thread_id: thread_id.into(),
            branch: git_branch(&folder)
                .or(thread.branch.clone())
                .unwrap_or_default(),
            worktree_path: path.clone(),
        },
        other => return Err((StatusCode::BAD_REQUEST, format!("unknown mode {other}"))),
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("workspace_folder_{}", uuid::Uuid::now_v7().simple()),
        command,
    })
    .map_err(|e| (StatusCode::CONFLICT, e))?;
    Ok(WorkspaceFolderResult {
        mode: body.mode.clone(),
        path,
    })
}

async fn api_post(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<WorkspaceFolderBody>,
) -> Result<Json<WorkspaceFolderResult>, ApiError> {
    change_folder(&rt, &thread_id, &body, &home_dir()).map(Json)
}

pub fn workspace_folder_router() -> Router<Arc<CoreRuntime>> {
    Router::new().route("/api/threads/{thread_id}/workspace-folder", post(api_post))
}

/// `moveThreadWorkspace` with a `project` target refuses a project whose folder is gone
/// ("Could not change the workspace." on the client). `update_thread` with a `project_id`
/// pointing at such a project is refused before it reaches the orchestrator.
pub fn move_refusal(rt: &CoreRuntime, cmd: &OrchestrationCommand) -> Option<ApiError> {
    // A move to a project, or a new worktree thread of a project (the worktree is made from its folder).
    let pid = match cmd {
        OrchestrationCommand::UpdateThread {
            project_id: Some(pid),
            ..
        } => pid,
        OrchestrationCommand::CreateThread {
            project_id,
            use_worktree: true,
            ..
        } => project_id,
        _ => return None,
    };
    if pid == crate::thread::no_project::NO_PROJECT_ID {
        return None;
    }
    let st = rt.store.load_orchestrator_state().ok()?;
    let project = st.projects.get(pid)?;
    if Path::new(&project.root_path).is_dir() {
        return None;
    }
    Some((
        StatusCode::CONFLICT,
        format!("The project folder is missing: {}", project.root_path),
    ))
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

    fn seed(rt: &Arc<CoreRuntime>, root: &Path) {
        rt.dispatch(CommandEnvelope {
            idempotency_key: "cp".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj".into(),
                name: "p".into(),
                root_path: root.join("gone").to_string_lossy().into(),
            },
        })
        .unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: "ct".into(),
            command: OrchestrationCommand::CreateThread {
                thread_id: "thr".into(),
                project_id: "prj".into(),
                title: "t".into(),
                provider_instance_id: "replay".into(),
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
    }

    #[test]
    fn validates_folders() {
        // tempfile names start with ".tmp" (hidden): use a visible prefix.
        let dir = tempfile::Builder::new()
            .prefix("wsfolder")
            .tempdir()
            .unwrap();
        let home = dir.path().canonicalize().unwrap();
        std::fs::create_dir_all(home.join("code/app")).unwrap();
        std::fs::create_dir_all(home.join(".secret/inner")).unwrap();
        std::fs::write(home.join("file.txt"), "x").unwrap();
        assert_eq!(
            validate_folder("~/code/app", &home, &[]).unwrap(),
            home.join("code/app")
        );
        assert_eq!(validate_folder("~", &home, &[]).unwrap(), home);
        assert_eq!(
            validate_folder("code/app", &home, &[]).unwrap_err().0,
            StatusCode::BAD_REQUEST
        );
        assert!(validate_folder("~/nope", &home, &[]).is_err());
        assert!(validate_folder("~/file.txt", &home, &[]).is_err());
        assert!(
            validate_folder("~/.secret/inner", &home, &[]).is_err(),
            "hidden component"
        );
        assert!(
            validate_folder("~/code/app/../../.secret", &home, &[]).is_err(),
            "dot-dot resolved first"
        );
    }

    #[tokio::test]
    async fn project_directory_moves_the_project_and_directory_binds_the_thread() {
        // tempfile names start with ".tmp" (hidden): use a visible prefix.
        let dir = tempfile::Builder::new()
            .prefix("wsfolder")
            .tempdir()
            .unwrap();
        let home = dir.path().canonicalize().unwrap();
        let rt = runtime(&home);
        seed(&rt, &home);
        std::fs::create_dir_all(home.join("moved")).unwrap();
        std::fs::create_dir_all(home.join("wt")).unwrap();

        let r = change_folder(
            &rt,
            "thr",
            &WorkspaceFolderBody {
                mode: "project-directory".into(),
                path: "~/moved".into(),
            },
            &home,
        )
        .unwrap();
        assert_eq!(r.path, home.join("moved").to_string_lossy());
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            st.projects["prj"].root_path,
            home.join("moved").to_string_lossy()
        );
        let ws = crate::thread::worktree_setup::thread_workspace(&rt, "thr").unwrap();
        assert!(ws.exists && ws.change_project);

        change_folder(
            &rt,
            "thr",
            &WorkspaceFolderBody {
                mode: "directory".into(),
                path: home.join("wt").to_string_lossy().into(),
            },
            &home,
        )
        .unwrap();
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(
            st.threads["thr"].worktree_path.as_deref(),
            Some(home.join("wt").to_string_lossy().as_ref())
        );
        let ws = crate::thread::worktree_setup::thread_workspace(&rt, "thr").unwrap();
        assert!(ws.exists && !ws.change_project);

        let bad = change_folder(
            &rt,
            "thr",
            &WorkspaceFolderBody {
                mode: "elsewhere".into(),
                path: "~".into(),
            },
            &home,
        )
        .unwrap_err();
        assert_eq!(bad.0, StatusCode::BAD_REQUEST);
        let missing = change_folder(
            &rt,
            "nope",
            &WorkspaceFolderBody {
                mode: "directory".into(),
                path: "~".into(),
            },
            &home,
        )
        .unwrap_err();
        assert_eq!(missing.0, StatusCode::NOT_FOUND);
    }
    #[test]
    fn moving_to_a_project_without_folder_is_refused() {
        let dir = tempfile::Builder::new()
            .prefix("wsfolder")
            .tempdir()
            .unwrap();
        let home = dir.path().canonicalize().unwrap();
        let rt = runtime(&home);
        seed(&rt, &home);
        let mv = |pid: &str| OrchestrationCommand::UpdateThread {
            thread_id: "thr".into(),
            title: None,
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: Some(pid.into()),
        };
        // "prj" points at `gone`, which does not exist.
        assert_eq!(
            move_refusal(&rt, &mv("prj")).unwrap().0,
            StatusCode::CONFLICT
        );
        std::fs::create_dir_all(home.join("gone")).unwrap();
        assert!(move_refusal(&rt, &mv("prj")).is_none());
        assert!(
            move_refusal(&rt, &mv("prj_unknown")).is_none(),
            "the orchestrator reports unknown projects"
        );
    }

    #[test]
    fn new_worktree_thread_in_a_project_without_folder_is_refused() {
        let dir = tempfile::Builder::new()
            .prefix("wsfolder")
            .tempdir()
            .unwrap();
        let home = dir.path().canonicalize().unwrap();
        let rt = runtime(&home);
        seed(&rt, &home);
        let create = |worktree: bool| OrchestrationCommand::CreateThread {
            thread_id: "thr_new".into(),
            project_id: "prj".into(),
            title: "t".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: worktree,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        };
        let refused = move_refusal(&rt, &create(true)).unwrap();
        assert_eq!(refused.0, StatusCode::CONFLICT);
        assert!(refused.1.starts_with("The project folder is missing"));
        assert!(
            move_refusal(&rt, &create(false)).is_none(),
            "a local thread opens without a worktree"
        );
    }
}
