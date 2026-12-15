//! Remote launch of the Mac app (Fondation Connect "Start Fondation on <Mac>").
//!
//! With "Keep reachable when Fondation is closed", the daemon runs as a per-user LaunchAgent
//! (`com.ultra.fondation.daemon`, KeepAlive) independent of the app, T3 style (T3 installs its
//! server as a boot service). The phone then always reaches the daemon while the Mac is awake,
//! and can open the Mac app through it. These routes go through the same Noise channel as
//! everything else, so only approved devices of the account can call them.
//!
//! - `GET /api/host/app`: `{ app_running, keep_reachable, launched_by, platform }`
//! - `POST /api/host/app/open`: opens Fondation.app (macOS `open -b`), answers at once; the
//!   caller polls `GET` for progress.

use axum::Json;
use axum::Router;
use axum::http::StatusCode;
use axum::routing::{get, post};
use serde_json::{Value, json};

pub const AGENT_LABEL: &str = "com.ultra.fondation.daemon";
pub const APP_BUNDLE_ID: &str = "com.ultra.fondation.mac";
const APP_PROCESS: &str = "FondationMac";

pub fn host_app_router<S: Clone + Send + Sync + 'static>() -> Router<S> {
    Router::new()
        .route("/api/host/app", get(app_status))
        .route("/api/host/app/open", post(open_app))
}

/// True when the LaunchAgent plist of the keep-reachable daemon is installed.
pub fn keep_reachable_installed() -> bool {
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .map(|h| {
            h.join("Library/LaunchAgents")
                .join(format!("{AGENT_LABEL}.plist"))
                .exists()
        })
        .unwrap_or(false)
}

/// The app's process is running. Reads the process table through libproc instead of spawning
/// `pgrep`: no child process, so it works whatever the daemon's SIGCHLD disposition is (a child
/// spawned from the app-launched daemon could not be waited for).
async fn app_running() -> bool {
    process_running(APP_PROCESS)
}

#[cfg(target_os = "macos")]
fn process_running(name: &str) -> bool {
    use std::os::raw::{c_int, c_void};
    unsafe extern "C" {
        fn proc_listallpids(buffer: *mut c_void, buffersize: c_int) -> c_int;
        fn proc_name(pid: c_int, buffer: *mut c_void, buffersize: u32) -> c_int;
    }
    let mut pids = vec![0 as c_int; 8192];
    // SAFETY: the buffer is valid for its full byte size; libproc writes at most that much.
    let n = unsafe {
        proc_listallpids(
            pids.as_mut_ptr().cast(),
            (pids.len() * std::mem::size_of::<c_int>()) as c_int,
        )
    };
    if n <= 0 {
        return false;
    }
    let mut buf = [0u8; 256];
    pids[..(n as usize).min(pids.len())].iter().any(|&pid| {
        // SAFETY: buf is a valid 256-byte buffer; proc_name returns the bytes written.
        let len = unsafe { proc_name(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
        len > 0 && &buf[..len as usize] == name.as_bytes()
    })
}

#[cfg(not(target_os = "macos"))]
fn process_running(_name: &str) -> bool {
    false
}

async fn status() -> Value {
    json!({
        "app_running": app_running().await,
        "keep_reachable": keep_reachable_installed(),
        "launched_by": std::env::var("FONDATION_LAUNCHED_BY").unwrap_or_else(|_| "app".into()),
        "platform": std::env::consts::OS,
    })
}

async fn app_status() -> Json<Value> {
    Json(status().await)
}

async fn open_app() -> Result<Json<Value>, (StatusCode, String)> {
    if !cfg!(target_os = "macos") {
        return Err((StatusCode::NOT_IMPLEMENTED, "Only on macOS.".into()));
    }
    if app_running().await {
        return Ok(Json(json!({ "started": false, "app_running": true })));
    }
    let out = tokio::process::Command::new("/usr/bin/open")
        .args(["-b", APP_BUNDLE_ID])
        .output()
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if !out.status.success() {
        let msg = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err((
            StatusCode::BAD_GATEWAY,
            if msg.is_empty() {
                "Could not open Fondation.".into()
            } else {
                msg
            },
        ));
    }
    tracing::info!("host_app_opened_remotely");
    Ok(Json(json!({ "started": true, "app_running": false })))
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    #[test]
    fn finds_a_running_process_by_name() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let found = super::process_running("sleep");
        let _ = child.kill();
        let _ = child.wait();
        assert!(found);
        assert!(!super::process_running("no-such-process-fondation"));
    }
}
