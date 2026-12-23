//! Remote control of the Mac app and of this daemon (Fondation Connect "Start Fondation on
//! <Mac>", mobile "Relaunch Mac app" and "Restart Fondation service").
//!
//! With "Keep reachable when Fondation is closed", the daemon runs as a per-user LaunchAgent
//! (`com.ultra.fondation.daemon`, `KeepAlive` true, `ThrottleInterval` 5) independent of the app.
//! The phone then always reaches the daemon
//! while the Mac is awake, and can open or relaunch the Mac app through it. These routes go
//! through the same guard and Noise channel as every other route, so only approved devices of
//! the account (or a local client with the API token) can call them.
//!
//! - `GET /api/host/app`: `{ app_running, keep_reachable, launched_by, platform, can_relaunch,
//!   daemon_restart_via, relaunch }`. `relaunch` is the last relaunch (stage, target, outcome)
//!   or null; clients poll it for progress.
//! - `POST /api/host/app/open`: opens Fondation.app (macOS `open -b`), answers at once.
//! - `POST /api/host/relaunch` `{ "target": "app" | "daemon" }`:
//!   - `app`: asks the app to quit, force-kills it when it has not quit after a grace period,
//!     then opens it again. Answers 202 at once; progress is in `GET /api/host/app`.
//!   - `daemon`: answers 202 first, then stops this daemon cleanly (the SIGTERM path: running
//!     turns drain and are kept for resume, see `restart_resume`). Under the LaunchAgent the
//!     process exits and launchd starts it again (`KeepAlive` true restarts on any exit). Under
//!     the app or in a terminal nothing would start it again, so it re-executes itself in place
//!     after the clean shutdown ([`reexec_requested`], called by `fondationd`).
//!
//!   A relaunch already under way answers 409; another one within [`COOLDOWN`] answers 429
//!   with `Retry-After`.
//!
//! Every process side effect goes through [`HostLauncher`], so tests install a fake one
//! ([`HostControl::set_launcher`]) and never quit, kill or open the real app.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use axum::Json;
use axum::Router;
use axum::extract::State;
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::FondationRuntime;

pub const AGENT_LABEL: &str = "com.ultra.fondation.daemon";
pub const APP_BUNDLE_ID: &str = "com.ultra.fondation.mac";
const APP_PROCESS: &str = "FondationMac";

/// Minimum time between two accepted relaunches (any target).
pub const COOLDOWN: Duration = Duration::from_secs(20);

/// Set by a daemon restart that no supervisor would undo: `fondationd` re-executes itself after
/// the graceful shutdown instead of exiting.
static REEXEC_REQUESTED: AtomicBool = AtomicBool::new(false);

/// True when a remote "Restart Fondation service" asked this process to re-execute itself
/// after its graceful shutdown (no launchd job to start it again).
pub fn reexec_requested() -> bool {
    REEXEC_REQUESTED.load(Ordering::SeqCst)
}

/// Restarts this daemon on its binary after a self-update: the SIGTERM path of `fondationd up`
/// drains the running turns and keeps them for resume, stops the providers, then re-executes the
/// (new) binary in place. Replacing the process at once lost the turn in progress.
pub(crate) fn restart_cleanly_in_place() {
    REEXEC_REQUESTED.store(true, Ordering::SeqCst);
    stop_self();
}

/// Starts the clean shutdown of this daemon: SIGTERM to itself, which `fondationd up` handles.
/// Sent directly: `signal_pid` refuses pid 1, which this daemon is when it is the entry point of
/// a container.
/// Windows has no such signal by PID: [`stop_requested`] wakes `fondationd up` in process.
#[cfg(unix)]
fn stop_self() {
    // SAFETY: a signal to this process, whose handler `fondationd up` installed.
    if unsafe { libc::kill(libc::getpid(), libc::SIGTERM) } != 0 {
        let e = std::io::Error::last_os_error();
        tracing::warn!(error = %e, "host_daemon_stop_signal_failed");
    }
}

/// Windows: the stop `fondationd up` waits for besides the console events ([`stop_requested`]).
#[cfg(windows)]
static STOP: tokio::sync::Notify = tokio::sync::Notify::const_new();

/// Windows: every stop asked here is a restart. `fondationd up` runs its graceful shutdown, then
/// exits with `EXIT_RESTART_REQUESTED` under the launcher, or starts its binary again once the
/// data directory lock is released.
#[cfg(windows)]
fn stop_self() {
    REEXEC_REQUESTED.store(true, Ordering::SeqCst);
    // A permit is kept when `fondationd` is not waiting yet.
    STOP.notify_one();
}

/// Windows: resolves once [`stop_self`] asked this daemon to stop (for a restart).
#[cfg(windows)]
pub async fn stop_requested() {
    STOP.notified().await;
}

#[cfg(not(any(unix, windows)))]
fn stop_self() {
    let err = reexec_self();
    tracing::error!(error = %err, "host_daemon_restart_failed");
}

/// Replaces this process with a fresh start of the same binary and arguments. Only returns on
/// failure. Open files are close-on-exec (Rust default), so the data directory lock and the
/// listening socket are released for the new image.
#[cfg(unix)]
pub fn reexec_self() -> String {
    use std::os::unix::process::CommandExt;
    let exe = match std::env::current_exe() {
        Ok(p) => p,
        Err(e) => return format!("current_exe: {e}"),
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    let err = std::process::Command::new(exe).args(args).exec();
    err.to_string()
}

/// Windows: starts the same binary with the same arguments, then exits this process. Only
/// returns when the new process could not be started.
#[cfg(not(unix))]
pub fn reexec_self() -> String {
    let exe = match std::env::current_exe() {
        Ok(p) => p,
        Err(e) => return format!("current_exe: {e}"),
    };
    let args: Vec<std::ffi::OsString> = std::env::args_os().skip(1).collect();
    match std::process::Command::new(exe)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
    {
        Ok(child) => {
            tracing::info!(pid = child.id(), "daemon_restarted_in_new_process");
            std::process::exit(0)
        }
        Err(e) => e.to_string(),
    }
}

/// Who starts this daemon again after it exits.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DaemonRestart {
    /// The keep-reachable LaunchAgent (`KeepAlive` true): exit, launchd starts it again.
    Launchd,
    /// No launchd job (started by the app or by hand): re-execute in place after the shutdown.
    Reexec,
}

impl DaemonRestart {
    /// From the environment the app or the LaunchAgent plist gives the daemon.
    pub fn from_env() -> Self {
        if launched_by() == "agent" {
            Self::Launchd
        } else {
            Self::Reexec
        }
    }
}

fn launched_by() -> String {
    std::env::var("FONDATION_LAUNCHED_BY").unwrap_or_else(|_| "app".into())
}

/// Process side effects of the host routes. Methods are blocking; the routes call them on the
/// blocking pool.
pub trait HostLauncher: Send + Sync + 'static {
    /// The Mac app's process is running.
    fn app_running(&self) -> bool;
    /// Asks the app to quit the normal way (it may refuse or hang).
    fn request_quit(&self) -> Result<(), String>;
    /// Kills every process of the app.
    fn force_kill(&self) -> Result<(), String>;
    /// Opens the app.
    fn open_app(&self) -> Result<(), String>;
    /// Called before the app is asked to quit when this daemon belongs to the app (no
    /// LaunchAgent): the app stops its daemon when it quits, so something that outlives this
    /// process must open it again.
    fn arm_reopen_after_quit(&self) {}
    /// Stops this daemon so that it starts again (`how`). Called after the response is sent.
    fn restart_daemon(&self, how: DaemonRestart);
}

/// The real launcher (macOS): libproc, `osascript`, `kill`, `open`.
pub struct SystemLauncher;

impl HostLauncher for SystemLauncher {
    fn app_running(&self) -> bool {
        !process_pids(APP_PROCESS).is_empty()
    }

    fn request_quit(&self) -> Result<(), String> {
        // An Apple Event, like Quit in the Dock: the app saves and stops its daemon cleanly.
        // Bounded so a hung app (or a pending automation prompt) cannot block the sequence.
        let script = format!(
            "with timeout of 5 seconds\ntell application id \"{APP_BUNDLE_ID}\" to quit\nend timeout"
        );
        run_bounded(
            std::process::Command::new("/usr/bin/osascript").args(["-e", &script]),
            Duration::from_secs(7),
        )
    }

    fn force_kill(&self) -> Result<(), String> {
        let pids = process_pids(APP_PROCESS);
        for pid in &pids {
            let _ = u32::try_from(*pid).map(|p| fondation_platform::process::signal_pid(p, false));
        }
        if pids.is_empty() {
            Err("no process to kill".into())
        } else {
            Ok(())
        }
    }

    fn open_app(&self) -> Result<(), String> {
        let out = std::process::Command::new("/usr/bin/open")
            .args(["-b", APP_BUNDLE_ID])
            .output()
            .map_err(|e| e.to_string())?;
        if out.status.success() {
            Ok(())
        } else {
            let msg = String::from_utf8_lossy(&out.stderr).trim().to_string();
            Err(if msg.is_empty() {
                "Could not open Fondation.".into()
            } else {
                msg
            })
        }
    }

    #[cfg(unix)]
    fn arm_reopen_after_quit(&self) {
        // Own process group, no stdio, not waited for: it survives this daemon. Waits up to
        // 60 s for the app to be gone, then opens it (a no-op when the sequence already did).
        let script = format!(
            "i=0; while /usr/bin/pgrep -xq {APP_PROCESS} && [ $i -lt 120 ]; do sleep 0.5; i=$((i+1)); done; sleep 1; /usr/bin/open -b {APP_BUNDLE_ID}"
        );
        let mut cmd = std::process::Command::new("/bin/sh");
        cmd.args(["-c", &script])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
        match cmd.spawn() {
            Ok(child) => {
                tracing::info!(pid = child.id(), "host_app_reopen_guard_armed");
            }
            Err(e) => tracing::warn!(error = %e, "host_app_reopen_guard_failed"),
        }
    }

    fn restart_daemon(&self, how: DaemonRestart) {
        if how == DaemonRestart::Reexec {
            REEXEC_REQUESTED.store(true, Ordering::SeqCst);
        }
        // The SIGTERM path of `fondationd up`: drain, persist and stop the turns, then exit
        // (launchd starts it again) or re-execute.
        stop_self();
    }
}

/// Runs a command and waits for it at most `limit`, then kills it.
fn run_bounded(cmd: &mut std::process::Command, limit: Duration) -> Result<(), String> {
    let mut child = cmd
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|e| e.to_string())?;
    let t0 = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(status)) => {
                let msg = child
                    .stderr
                    .take()
                    .map(fondation_platform::lines::read_text)
                    .unwrap_or_default();
                return Err(format!("{status}: {}", msg.trim()));
            }
            Ok(None) if t0.elapsed() < limit => std::thread::sleep(Duration::from_millis(100)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("timed out".into());
            }
            // SIGCHLD ignored by the parent: the child was reaped already, its status is lost.
            Err(_) => return Ok(()),
        }
    }
}

/// Delays of the app relaunch sequence.
#[derive(Debug, Clone, Copy)]
pub struct RelaunchTimings {
    /// Time the app gets to quit after the quit request, before it is killed.
    pub quit_grace: Duration,
    /// Time the processes get to disappear after the kill.
    pub kill_grace: Duration,
    /// Time the app gets to run again after `open`.
    pub open_wait: Duration,
    /// Poll interval of the process table.
    pub poll: Duration,
    /// Delay between the 202 answer and the daemon stop, so the answer leaves the socket.
    pub daemon_answer_delay: Duration,
}

impl Default for RelaunchTimings {
    fn default() -> Self {
        Self {
            quit_grace: Duration::from_secs(10),
            kill_grace: Duration::from_secs(3),
            open_wait: Duration::from_secs(30),
            poll: Duration::from_millis(250),
            daemon_answer_delay: Duration::from_millis(500),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RelaunchTarget {
    App,
    Daemon,
}

/// Progress of the last relaunch, as `GET /api/host/app` reports it.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct RelaunchStatus {
    pub id: u64,
    pub target: RelaunchTarget,
    /// quitting | force_killing | opening | waiting | restarting | done | failed
    pub stage: &'static str,
    /// The app did not quit when asked and was killed.
    pub forced: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    pub started_at_ms: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finished_at_ms: Option<i64>,
}

impl RelaunchStatus {
    fn finished(&self) -> bool {
        matches!(self.stage, "done" | "failed")
    }
}

/// Launcher, supervisor and relaunch state of this daemon (one per runtime).
pub struct HostControl {
    launcher: Mutex<Arc<dyn HostLauncher>>,
    restart: Mutex<DaemonRestart>,
    timings: Mutex<RelaunchTimings>,
    last: Mutex<Option<(Instant, RelaunchStatus)>>,
    cooldown: Mutex<Duration>,
}

impl Default for HostControl {
    fn default() -> Self {
        Self::from_env()
    }
}

impl HostControl {
    pub fn from_env() -> Self {
        Self {
            launcher: Mutex::new(Arc::new(SystemLauncher)),
            restart: Mutex::new(DaemonRestart::from_env()),
            timings: Mutex::new(RelaunchTimings::default()),
            last: Mutex::new(None),
            cooldown: Mutex::new(COOLDOWN),
        }
    }

    /// Replaces the launcher (tests: a fake that never touches the real app).
    pub fn set_launcher(&self, launcher: Arc<dyn HostLauncher>) {
        *self.launcher.lock() = launcher;
    }

    pub fn set_daemon_restart(&self, how: DaemonRestart) {
        *self.restart.lock() = how;
    }

    pub fn set_timings(&self, timings: RelaunchTimings) {
        *self.timings.lock() = timings;
    }

    pub fn set_cooldown(&self, cooldown: Duration) {
        *self.cooldown.lock() = cooldown;
    }

    fn launcher(&self) -> Arc<dyn HostLauncher> {
        Arc::clone(&self.launcher.lock())
    }

    pub fn relaunch_status(&self) -> Option<RelaunchStatus> {
        self.last.lock().as_ref().map(|(_, s)| s.clone())
    }

    fn update(&self, id: u64, f: impl FnOnce(&mut RelaunchStatus)) {
        if let Some((_, s)) = self.last.lock().as_mut()
            && s.id == id
        {
            f(s);
        }
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

pub fn host_app_router<S: Clone + Send + Sync + 'static>(rt: Arc<FondationRuntime>) -> Router<S> {
    Router::new()
        .route("/api/host/app", get(app_status))
        .route("/api/host/app/open", post(open_app))
        .route("/api/host/relaunch", post(relaunch))
        .with_state(rt)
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

/// Pids of the processes with this name. Reads the process table through libproc instead of
/// spawning `pgrep`: no child process, so it works whatever the daemon's SIGCHLD disposition is
/// (a child spawned from the app-launched daemon could not be waited for).
#[cfg(target_os = "macos")]
fn process_pids(name: &str) -> Vec<i32> {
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
        return Vec::new();
    }
    let mut buf = [0u8; 256];
    pids[..(n as usize).min(pids.len())]
        .iter()
        .copied()
        .filter(|&pid| {
            // SAFETY: buf is a valid 256-byte buffer; proc_name returns the bytes written.
            let len = unsafe { proc_name(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
            pid > 0 && len > 0 && &buf[..len as usize] == name.as_bytes()
        })
        .collect()
}

#[cfg(not(target_os = "macos"))]
fn process_pids(_name: &str) -> Vec<i32> {
    Vec::new()
}

async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

async fn app_running(launcher: &Arc<dyn HostLauncher>) -> bool {
    let l = Arc::clone(launcher);
    blocking(move || l.app_running()).await.unwrap_or(false)
}

async fn status(rt: &FondationRuntime) -> Value {
    let control = &rt.host_control;
    // The stage first: "done" is set once the app runs, so an app looked for after it is there.
    // The other way round, one answer could say "done" and "app not running" at once.
    let relaunch = control.relaunch_status();
    json!({
        "app_running": app_running(&control.launcher()).await,
        "keep_reachable": keep_reachable_installed(),
        "launched_by": launched_by(),
        "platform": std::env::consts::OS,
        "can_relaunch": cfg!(target_os = "macos"),
        "daemon_restart_via": *control.restart.lock(),
        "relaunch": relaunch,
    })
}

async fn app_status(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    Json(status(&rt).await)
}

async fn open_app(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if !cfg!(target_os = "macos") {
        return Err((StatusCode::NOT_IMPLEMENTED, "Only on macOS.".into()));
    }
    let launcher = rt.host_control.launcher();
    if app_running(&launcher).await {
        return Ok(Json(json!({ "started": false, "app_running": true })));
    }
    blocking(move || launcher.open_app())
        .await
        .unwrap_or_else(|| Err("Could not open Fondation.".into()))
        .map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
    tracing::info!("host_app_opened_remotely");
    Ok(Json(json!({ "started": true, "app_running": false })))
}

#[derive(Debug, Deserialize)]
struct RelaunchBody {
    target: RelaunchTarget,
}

fn refusal(code: StatusCode, reason: &str, message: &str, retry_after: Option<u64>) -> Response {
    let mut res = (
        code,
        Json(json!({ "error": reason, "message": message, "retry_after_s": retry_after })),
    )
        .into_response();
    if let Some(s) = retry_after
        && let Ok(v) = HeaderValue::from_str(&s.to_string())
    {
        res.headers_mut().insert(header::RETRY_AFTER, v);
    }
    res
}

async fn relaunch(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<RelaunchBody>,
) -> Response {
    if !cfg!(target_os = "macos") && body.target == RelaunchTarget::App {
        return refusal(
            StatusCode::NOT_IMPLEMENTED,
            "unsupported",
            "Only on macOS.",
            None,
        );
    }
    let control = &rt.host_control;
    let cooldown = *control.cooldown.lock();
    // Check and claim under one lock: two taps at once start one relaunch.
    let id = {
        let mut last = control.last.lock();
        if let Some((at, s)) = last.as_ref() {
            if s.target == RelaunchTarget::App && !s.finished() {
                tracing::info!(relaunch_target = ?body.target, running = s.id, "host_relaunch_refused_busy");
                return refusal(
                    StatusCode::CONFLICT,
                    "in_progress",
                    "A relaunch is already under way.",
                    None,
                );
            }
            let since = at.elapsed();
            if since < cooldown {
                let wait = (cooldown - since).as_secs().max(1);
                tracing::info!(relaunch_target = ?body.target, retry_after_s = wait, "host_relaunch_refused_cooldown");
                return refusal(
                    StatusCode::TOO_MANY_REQUESTS,
                    "cooldown",
                    "Fondation was relaunched a moment ago. Try again shortly.",
                    Some(wait),
                );
            }
        }
        let id = last.as_ref().map(|(_, s)| s.id + 1).unwrap_or(1);
        *last = Some((
            Instant::now(),
            RelaunchStatus {
                id,
                target: body.target,
                stage: match body.target {
                    RelaunchTarget::App => "quitting",
                    RelaunchTarget::Daemon => "restarting",
                },
                forced: false,
                message: None,
                started_at_ms: now_ms(),
                finished_at_ms: None,
            },
        ));
        id
    };
    let timings = *control.timings.lock();
    match body.target {
        RelaunchTarget::App => {
            tracing::info!(relaunch_id = id, "host_app_relaunch_started");
            let rt2 = Arc::clone(&rt);
            tokio::spawn(async move { relaunch_app(rt2, id, timings).await });
            (
                StatusCode::ACCEPTED,
                Json(json!({ "accepted": true, "id": id, "target": "app" })),
            )
                .into_response()
        }
        RelaunchTarget::Daemon => {
            let how = *control.restart.lock();
            tracing::info!(relaunch_id = id, via = ?how, "host_daemon_restart_requested");
            let launcher = control.launcher();
            tokio::spawn(async move {
                // Let the 202 leave the socket before the shutdown starts.
                tokio::time::sleep(timings.daemon_answer_delay).await;
                let _ = blocking(move || launcher.restart_daemon(how)).await;
            });
            (
                StatusCode::ACCEPTED,
                Json(json!({ "accepted": true, "id": id, "target": "daemon", "restart_via": how })),
            )
                .into_response()
        }
    }
}

/// Waits until `running` returns `want`, at most `limit`. True when it did.
async fn wait_for(
    launcher: &Arc<dyn HostLauncher>,
    want: bool,
    limit: Duration,
    poll: Duration,
) -> bool {
    let t0 = Instant::now();
    loop {
        if app_running(launcher).await == want {
            return true;
        }
        if t0.elapsed() >= limit {
            return false;
        }
        tokio::time::sleep(poll).await;
    }
}

async fn relaunch_app(rt: Arc<FondationRuntime>, id: u64, t: RelaunchTimings) {
    let control = &rt.host_control;
    let launcher = control.launcher();
    let t0 = Instant::now();
    let fail = |message: String| {
        tracing::warn!(relaunch_id = id, error = %message, "host_app_relaunch_failed");
        control.update(id, |s| {
            s.stage = "failed";
            s.message = Some(message);
            s.finished_at_ms = Some(now_ms());
        });
    };
    if app_running(&launcher).await {
        // The app stops a daemon it started when it quits: then this sequence ends with the
        // process, and the guard opens the app again.
        if *control.restart.lock() != DaemonRestart::Launchd {
            let l = Arc::clone(&launcher);
            let _ = blocking(move || l.arm_reopen_after_quit()).await;
        }
        let l = Arc::clone(&launcher);
        if let Some(Err(e)) = blocking(move || l.request_quit()).await {
            tracing::info!(relaunch_id = id, error = %e, "host_app_quit_request_failed");
        }
        if !wait_for(&launcher, false, t.quit_grace, t.poll).await {
            tracing::info!(
                relaunch_id = id,
                grace_ms = t.quit_grace.as_millis() as u64,
                "host_app_force_kill"
            );
            control.update(id, |s| {
                s.stage = "force_killing";
                s.forced = true;
            });
            let l = Arc::clone(&launcher);
            if let Some(Err(e)) = blocking(move || l.force_kill()).await {
                tracing::info!(relaunch_id = id, error = %e, "host_app_force_kill_error");
            }
            if !wait_for(&launcher, false, t.kill_grace, t.poll).await {
                fail("Fondation did not stop on the Mac.".into());
                return;
            }
        }
    }
    control.update(id, |s| s.stage = "opening");
    let l = Arc::clone(&launcher);
    match blocking(move || l.open_app()).await {
        Some(Ok(())) => {}
        Some(Err(e)) => return fail(e),
        None => return fail("Could not open Fondation.".into()),
    }
    control.update(id, |s| s.stage = "waiting");
    if !wait_for(&launcher, true, t.open_wait, t.poll).await {
        fail("Fondation did not open on the Mac.".into());
        return;
    }
    let forced = control.relaunch_status().is_some_and(|s| s.forced);
    tracing::info!(
        relaunch_id = id,
        forced,
        duration_ms = t0.elapsed().as_millis() as u64,
        "host_app_relaunched"
    );
    control.update(id, |s| {
        s.stage = "done";
        s.finished_at_ms = Some(now_ms());
    });
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    #[test]
    fn finds_a_running_process_by_name() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let found = super::process_pids("sleep").contains(&(child.id() as i32));
        let _ = child.kill();
        let _ = child.wait();
        assert!(found);
        assert!(super::process_pids("no-such-process-fondation").is_empty());
    }
}

/// `stop_self` in a daemon that is pid 1, as in a container: `kill` helpers refuse that pid, and the
/// kernel drops a signal pid 1 has no handler for.
#[cfg(all(test, target_os = "linux"))]
mod pid_1_tests {
    use fondation_platform::test_support::{OnCi, skip};
    use std::process::Command;

    const UNSHARE: [&str; 3] = ["--pid", "--fork", "--map-root-user"];
    const CHILD: &str = "FONDATION_TEST_PID_1";

    #[tokio::test]
    #[ignore = "child process of a_daemon_that_is_pid_1_stops_itself"]
    async fn pid_1_child() {
        if std::env::var_os(CHILD).is_none() {
            return;
        }
        assert_eq!(std::process::id(), 1);
        let kind = tokio::signal::unix::SignalKind::terminate();
        let mut term = tokio::signal::unix::signal(kind).unwrap();
        super::stop_self();
        tokio::time::timeout(std::time::Duration::from_secs(5), term.recv())
            .await
            .expect("SIGTERM");
        println!("pid 1 was stopped");
    }

    #[test]
    fn a_daemon_that_is_pid_1_stops_itself() {
        let can = Command::new("unshare").args(UNSHARE).arg("true").output();
        if !can.is_ok_and(|o| o.status.success()) {
            // Ubuntu 24.04 keeps user namespaces from a program without a profile.
            return skip(OnCi::MayLack, "unshare cannot make a pid namespace here");
        }
        let out = Command::new("unshare")
            .args(UNSHARE)
            .arg(std::env::current_exe().unwrap())
            .args(["--exact", "host_app::pid_1_tests::pid_1_child"])
            .args(["--ignored", "--nocapture"])
            .env(CHILD, "1")
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(text.contains("pid 1 was stopped"), "{out:?}");
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    /// A restart asked before `fondationd` waits is not lost, and it is a restart.
    #[tokio::test]
    async fn stop_self_wakes_the_daemon_for_a_restart() {
        super::stop_self();
        tokio::time::timeout(std::time::Duration::from_secs(2), super::stop_requested())
            .await
            .expect("stop_requested resolves");
        assert!(super::reexec_requested());
    }
}
