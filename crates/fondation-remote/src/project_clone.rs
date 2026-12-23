//! Background project clone.
//!
//! Adds the project first and clones its repository in the background: the new-thread draft
//! shows the clone's progress ("Wait for the project clone to finish." blocks sending), and the
//! banner offers Cancel, Retry and Remove. Fondation's `/api/sources/clone` clones synchronously;
//! this module adds the background form.
//!
//! - `POST /api/sources/clone-background` `{ url, parent, name }`: creates the empty target
//!   folder, registers the project and starts `git clone` into it. Returns the project.
//! - `GET /api/projects/{id}/clone`: `{ phase: "cloning" | "failed" | "cancelled" | "done", message }`, or
//!   `null` when the project was never cloned in the background.
//! - `POST /api/projects/{id}/clone/cancel`: stops a running clone (phase `cancelled`, a
//!   `ProjectCloneSnapshot` phase: the banner then reads "Cancelled cloning <name>").
//! - `POST /api/projects/{id}/clone/retry`: empties the folder of a failed or cancelled clone and
//!   clones again.
//!
//! Test hooks: `FONDATION_TEST_CLONE_DELAY_MS` waits before `git clone` starts (the phase stays
//! `cloning`), `FONDATION_TEST_CLONE_CANCEL_FAIL` and `FONDATION_TEST_CLONE_RETRY_FAIL` refuse
//! cancel and retry with a 500.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

type ApiError = (StatusCode, String);

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct CloneStatus {
    pub phase: String,
    pub message: Option<String>,
}

struct CloneJob {
    url: String,
    target: PathBuf,
    status: CloneStatus,
    /// Bumped on every start, so a stale worker never overwrites a newer run.
    run: u64,
    child: Option<Child>,
    cancelled: bool,
}

fn jobs() -> &'static Mutex<HashMap<String, CloneJob>> {
    static JOBS: OnceLock<Mutex<HashMap<String, CloneJob>>> = OnceLock::new();
    JOBS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn clone_status(project_id: &str) -> Option<CloneStatus> {
    jobs()
        .lock()
        .ok()?
        .get(project_id)
        .map(|j| j.status.clone())
}

fn hook(name: &str) -> bool {
    std::env::var(name)
        .map(|v| !v.is_empty() && v != "0")
        .unwrap_or(false)
}

/// Starts (or restarts) the clone of `project_id`. The worker runs on a plain thread.
fn start(project_id: &str, url: &str, target: &Path) {
    let run = {
        let mut map = jobs().lock().unwrap_or_else(PoisonError::into_inner);
        let job = map
            .entry(project_id.to_string())
            .or_insert_with(|| CloneJob {
                url: url.to_string(),
                target: target.to_path_buf(),
                status: CloneStatus {
                    phase: "cloning".into(),
                    message: None,
                },
                run: 0,
                child: None,
                cancelled: false,
            });
        job.run += 1;
        job.status = CloneStatus {
            phase: "cloning".into(),
            message: None,
        };
        job.cancelled = false;
        job.child = None;
        job.run
    };
    let pid = project_id.to_string();
    let url = url.to_string();
    let target = target.to_path_buf();
    std::thread::spawn(move || run_clone(&pid, run, &url, &target));
}

fn finish(pid: &str, run: u64, status: CloneStatus) {
    if let Ok(mut map) = jobs().lock()
        && let Some(job) = map.get_mut(pid)
        && job.run == run
    {
        job.child = None;
        if !job.cancelled {
            job.status = status;
        }
    }
}

fn run_clone(pid: &str, run: u64, url: &str, target: &Path) {
    let delay = std::env::var("FONDATION_TEST_CLONE_DELAY_MS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    let mut waited = 0;
    while waited < delay {
        std::thread::sleep(Duration::from_millis(100));
        waited += 100;
        let stop = jobs()
            .lock()
            .map(|m| {
                m.get(pid)
                    .map(|j| j.cancelled || j.run != run)
                    .unwrap_or(true)
            })
            .unwrap_or(true);
        if stop {
            return;
        }
    }
    let child = fondation_git::bound_network(&mut fondation_git::git_command(Path::new(".")))
        .args(["clone", "--quiet", "--", url])
        .arg(target)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn();
    let child = match child {
        Ok(c) => c,
        Err(e) => {
            finish(
                pid,
                run,
                CloneStatus {
                    phase: "failed".into(),
                    message: Some(e.to_string()),
                },
            );
            return;
        }
    };
    {
        let mut map = jobs().lock().unwrap_or_else(PoisonError::into_inner);
        match map.get_mut(pid) {
            Some(job) if job.run == run && !job.cancelled => job.child = Some(child),
            _ => {
                let mut c = child;
                let _ = c.kill();
                let _ = c.wait();
                return;
            }
        }
    }
    loop {
        std::thread::sleep(Duration::from_millis(100));
        let mut map = jobs().lock().unwrap_or_else(PoisonError::into_inner);
        let Some(job) = map.get_mut(pid) else { return };
        if job.run != run {
            return;
        }
        let Some(c) = job.child.as_mut() else { return };
        match c.try_wait() {
            Ok(Some(st)) => {
                let mut stderr = String::new();
                if let Some(mut e) = c.stderr.take() {
                    use std::io::Read;
                    let _ = e.read_to_string(&mut stderr);
                }
                job.child = None;
                if !job.cancelled {
                    job.status = if st.success() {
                        CloneStatus {
                            phase: "done".into(),
                            message: None,
                        }
                    } else {
                        let msg = stderr.trim().to_string();
                        CloneStatus {
                            phase: "failed".into(),
                            message: Some(if msg.is_empty() {
                                "The clone failed.".into()
                            } else {
                                msg
                            }),
                        }
                    };
                }
                return;
            }
            Ok(None) => {}
            Err(e) => {
                job.child = None;
                job.status = CloneStatus {
                    phase: "failed".into(),
                    message: Some(e.to_string()),
                };
                return;
            }
        }
    }
}

/// Stops a running clone. Errors when nothing is cloning.
pub fn cancel(project_id: &str) -> Result<CloneStatus, String> {
    let mut map = jobs().lock().map_err(|e| e.to_string())?;
    let job = map
        .get_mut(project_id)
        .ok_or("This project has no clone.")?;
    if job.status.phase != "cloning" {
        return Err("The clone is not running.".into());
    }
    job.cancelled = true;
    if let Some(mut c) = job.child.take() {
        let _ = c.kill();
        let _ = c.wait();
    }
    job.status = CloneStatus {
        phase: "cancelled".into(),
        message: None,
    };
    Ok(job.status.clone())
}

/// Empties the folder of a failed clone and starts it again.
pub fn retry(project_id: &str) -> Result<CloneStatus, String> {
    let (url, target) = {
        let map = jobs().lock().map_err(|e| e.to_string())?;
        let job = map.get(project_id).ok_or("This project has no clone.")?;
        if job.status.phase != "failed" && job.status.phase != "cancelled" {
            return Err("Only a failed or cancelled clone can be retried.".into());
        }
        (job.url.clone(), job.target.clone())
    };
    if target.exists() {
        std::fs::remove_dir_all(&target)
            .map_err(|e| format!("could not empty {}: {e}", target.display()))?;
    }
    std::fs::create_dir_all(&target)
        .map_err(|e| format!("could not create {}: {e}", target.display()))?;
    start(project_id, &url, &target);
    Ok(CloneStatus {
        phase: "cloning".into(),
        message: None,
    })
}

#[derive(Deserialize)]
pub(crate) struct BackgroundCloneReq {
    url: String,
    parent: String,
    name: String,
}

pub(crate) async fn api_clone_background(
    State(rt): State<Arc<FondationRuntime>>,
    Json(req): Json<BackgroundCloneReq>,
) -> Result<Json<crate::activity::AddedProject>, ApiError> {
    let name = fondation_git::sources::validate_folder_name(&req.name).map_err(|_| {
        (
            StatusCode::BAD_REQUEST,
            format!("invalid folder name: {}", req.name.trim()),
        )
    })?;
    let url = req.url.trim();
    if url.is_empty() {
        return Err((StatusCode::BAD_REQUEST, "missing repository URL".into()));
    }
    let target = PathBuf::from(req.parent.trim()).join(name);
    if target.is_absolute() && !fondation_platform::drive_path::is_folder_place(&target) {
        return Err((
            StatusCode::BAD_REQUEST,
            format!("not a folder: {}", req.parent.trim()),
        ));
    }
    if target.exists()
        && std::fs::read_dir(&target)
            .map(|mut d| d.next().is_some())
            .unwrap_or(true)
    {
        return Err((
            StatusCode::CONFLICT,
            format!("{} already exists", target.display()),
        ));
    }
    std::fs::create_dir_all(&target).map_err(|e| {
        (
            StatusCode::BAD_REQUEST,
            format!("could not create {}: {e}", target.display()),
        )
    })?;
    let added = crate::activity::register_project(&rt, &target, Some(name))?;
    start(&added.project_id, url, &target);
    Ok(Json(added))
}

async fn api_clone_status(AxumPath(project_id): AxumPath<String>) -> Json<Option<CloneStatus>> {
    Json(clone_status(&project_id))
}

async fn api_clone_cancel(
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<CloneStatus>, ApiError> {
    if hook("FONDATION_TEST_CLONE_CANCEL_FAIL") {
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            "The clone could not be stopped.".into(),
        ));
    }
    cancel(&project_id)
        .map(Json)
        .map_err(|e| (StatusCode::CONFLICT, e))
}

async fn api_clone_retry(
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<CloneStatus>, ApiError> {
    if hook("FONDATION_TEST_CLONE_RETRY_FAIL") {
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            "The clone could not be restarted.".into(),
        ));
    }
    retry(&project_id)
        .map(Json)
        .map_err(|e| (StatusCode::CONFLICT, e))
}

pub fn project_clone_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/sources/clone-background", post(api_clone_background))
        .route("/api/projects/{project_id}/clone", get(api_clone_status))
        .route(
            "/api/projects/{project_id}/clone/cancel",
            post(api_clone_cancel),
        )
        .route(
            "/api/projects/{project_id}/clone/retry",
            post(api_clone_retry),
        )
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .current_dir(dir)
            .args(args)
            .output()
            .unwrap()
            .status
            .success();
        assert!(ok, "git {args:?}");
    }

    fn wait_phase(pid: &str, phase: &str) -> CloneStatus {
        for _ in 0..100 {
            if let Some(s) = clone_status(pid)
                && s.phase == phase
            {
                return s;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        panic!("phase {phase} not reached: {:?}", clone_status(pid));
    }

    #[test]
    fn background_clone_finishes_and_failed_clone_retries() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("src");
        std::fs::create_dir_all(&src).unwrap();
        git(&src, &["init", "-q"]);
        std::fs::write(src.join("a.txt"), "a").unwrap();
        git(&src, &["add", "."]);
        git(
            &src,
            &[
                "-c",
                "user.email=t@t",
                "-c",
                "user.name=t",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "-qm",
                "init",
            ],
        );

        let ok_target = tmp.path().join("ok");
        std::fs::create_dir_all(&ok_target).unwrap();
        start("prj_clone_ok", src.to_str().unwrap(), &ok_target);
        wait_phase("prj_clone_ok", "done");
        assert!(ok_target.join("a.txt").exists());

        let bad_target = tmp.path().join("bad");
        std::fs::create_dir_all(&bad_target).unwrap();
        start(
            "prj_clone_bad",
            tmp.path().join("missing").to_str().unwrap(),
            &bad_target,
        );
        let failed = wait_phase("prj_clone_bad", "failed");
        assert!(failed.message.is_some());
        assert!(
            cancel("prj_clone_bad").is_err(),
            "a failed clone is not running"
        );
        // Retry with a working URL: point the job at the real source first.
        jobs().lock().unwrap().get_mut("prj_clone_bad").unwrap().url =
            src.to_string_lossy().to_string();
        assert_eq!(retry("prj_clone_bad").unwrap().phase, "cloning");
        wait_phase("prj_clone_bad", "done");
        assert!(bad_target.join("a.txt").exists());
        assert!(
            retry("prj_clone_bad").is_err(),
            "a finished clone is not retried"
        );
    }

    #[test]
    fn running_clone_can_be_cancelled() {
        let tmp = tempfile::tempdir().unwrap();
        let target = tmp.path().join("t");
        std::fs::create_dir_all(&target).unwrap();
        // Manual job in the cloning phase with no child yet (as during the test delay).
        jobs().lock().unwrap().insert(
            "prj_clone_cancel".into(),
            CloneJob {
                url: "x".into(),
                target: target.clone(),
                status: CloneStatus {
                    phase: "cloning".into(),
                    message: None,
                },
                run: 1,
                child: None,
                cancelled: false,
            },
        );
        let s = cancel("prj_clone_cancel").unwrap();
        assert_eq!(s.phase, "cancelled");
        assert_eq!(s.message, None);
        assert!(
            cancel("prj_clone_cancel").is_err(),
            "a cancelled clone is not running"
        );
        assert!(clone_status("prj_unknown").is_none());
    }
}
