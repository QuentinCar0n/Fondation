//! Tier B: an extension in its own process, spoken to in JSON-RPC over stdio ([`super::rpc`]).
//!
//! The process starts on first use (a UI render, an action, a state read), stops after
//! `resources.idle_shutdown_s` without use, and is killed when its memory passes
//! `resources.max_memory_mb` (sampled only while it runs). A crash or a kill for memory counts
//! as a failure; three within five minutes trip the [`Breaker`]: the extension stays stopped,
//! reports `state: "tripped"` and raises an `extension_tripped` notice. Turning it off and on
//! again resets the breaker.
//!
//! Routes, relative to `/ext/{id}`:
//! - `GET /ui/{contribution}?platform=macos` -> the `UINode` of `ui.render`
//! - `POST /actions/{action}` `{"contribution_id"?, "values"?}` -> the result of `action.invoke`
//! - `GET /state` -> the result of `state`
//!
//! Errors: 503 `{"error":"extension_tripped"}`, 409 `{"error":"extension_disabled"}`,
//! 502 `{"error":"extension_failed","message"}`.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use axum::extract::{Path as UrlPath, Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_ext_api::{Breaker, Extension, HostHandle, Manifest, Trip};
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::process::{Child, Command};
use tokio_util::sync::CancellationToken;

use super::limits::memory_bytes;
use super::rpc::RpcClient;

/// How often the memory of a running process is read.
pub const MEMORY_SAMPLE_EVERY: Duration = Duration::from_secs(5);

/// A tier B extension.
pub struct ProcessExtension {
    inner: Arc<Inner>,
}

struct Inner {
    manifest: Manifest,
    command: PathBuf,
    env: Vec<(String, String)>,
    host: OnceLock<HostHandle>,
    enabled: AtomicBool,
    tripped: AtomicBool,
    breaker: Mutex<Breaker>,
    proc: tokio::sync::Mutex<Option<Running>>,
    sample_every: Duration,
}

struct Running {
    client: Arc<RpcClient>,
    pid: u32,
    last_used: Arc<Mutex<Instant>>,
    /// Cancelled to end the process.
    kill: CancellationToken,
    /// Set before an ending the host asked for (idle, disable): not a failure.
    expected: Arc<AtomicBool>,
    /// Set before a kill that counts as a failure (memory, no answer to `initialize`).
    failed: Arc<AtomicBool>,
    exited: Arc<AtomicBool>,
}

#[derive(Debug, thiserror::Error)]
pub enum ProcessError {
    #[error("cannot read {0}: {1}")]
    Read(PathBuf, String),
    #[error(transparent)]
    Manifest(#[from] fondation_ext_api::ManifestError),
    #[error("the manifest has no [daemon] command")]
    NoCommand,
    #[error("command {0} not found")]
    CommandNotFound(String),
}

/// Finds `command`: an absolute path, next to the manifest, next to the daemon binary, in a
/// `target/{debug,release}` folder above the manifest (development), or on `PATH`.
fn resolve_command(dir: &Path, command: &str) -> Option<PathBuf> {
    let direct = PathBuf::from(command);
    if direct.is_absolute() {
        #[cfg(windows)]
        return with_exe(vec![direct], command)
            .into_iter()
            .find(|p| p.is_file());
        #[cfg(not(windows))]
        return direct.is_file().then_some(direct);
    }
    let mut candidates = vec![dir.join(command)];
    if let Some(exe_dir) = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf))
    {
        candidates.push(exe_dir.join(command));
    }
    for up in dir.ancestors() {
        candidates.push(up.join("target/debug").join(command));
        candidates.push(up.join("target/release").join(command));
    }
    if let Some(path) = std::env::var_os("PATH") {
        candidates.extend(path_dirs(&path).into_iter().map(|p| p.join(command)));
    }
    // Windows: `fondation-ext-echo` is built as `fondation-ext-echo.exe`.
    #[cfg(windows)]
    let candidates = with_exe(candidates, command);
    candidates.into_iter().find(|p| p.is_file())
}

/// The folders of a `PATH` value. Windows keeps only absolute ones: an empty or relative entry
/// (`;;`, `.`) would search the current folder.
fn path_dirs(path: &std::ffi::OsStr) -> Vec<PathBuf> {
    std::env::split_paths(path)
        .filter(|p| !cfg!(windows) || p.is_absolute())
        .collect()
}

#[cfg(all(test, windows))]
#[test]
fn relative_path_entries_are_not_searched_windows() {
    let dirs = path_dirs(std::ffi::OsStr::new(r"C:\a;;.;tools;C:\b"));
    assert_eq!(dirs, [PathBuf::from(r"C:\a"), PathBuf::from(r"C:\b")]);
}

/// Each candidate as `<candidate>.exe` first, then as written, when `command` has no extension.
#[cfg(windows)]
fn with_exe(candidates: Vec<PathBuf>, command: &str) -> Vec<PathBuf> {
    if Path::new(command).extension().is_some() {
        return candidates;
    }
    candidates
        .into_iter()
        .flat_map(|p| {
            let mut exe = p.clone().into_os_string();
            exe.push(".exe");
            [PathBuf::from(exe), p]
        })
        .collect()
}

/// A manifest's bare command is found as `<command>.exe` next to it (Windows).
#[cfg(all(test, windows))]
#[test]
fn from_manifest_finds_the_exe_of_a_bare_command_windows() {
    let dir = tempfile::tempdir().unwrap();
    let manifest = include_str!("../../../fondation-ext-echo/manifest.toml").replace(
        "command = \"fondation-ext-echo\"",
        "command = \"fondation-ext-zz-test\"",
    );
    std::fs::write(dir.path().join("manifest.toml"), manifest).unwrap();
    assert!(matches!(
        ProcessExtension::from_manifest(dir.path()),
        Err(ProcessError::CommandNotFound(_))
    ));
    std::fs::write(dir.path().join("fondation-ext-zz-test.exe"), "").unwrap();
    let ext = ProcessExtension::from_manifest(dir.path()).unwrap();
    assert_eq!(
        ext.inner.command,
        dir.path().join("fondation-ext-zz-test.exe")
    );
}

impl ProcessExtension {
    /// Reads `<dir>/manifest.toml` and finds its `[daemon] command`.
    pub fn from_manifest(dir: &Path) -> Result<Arc<Self>, ProcessError> {
        let path = dir.join("manifest.toml");
        let text =
            std::fs::read_to_string(&path).map_err(|e| ProcessError::Read(path, e.to_string()))?;
        let manifest = Manifest::parse(&text)?;
        let command = manifest
            .daemon
            .as_ref()
            .ok_or(ProcessError::NoCommand)?
            .command
            .clone();
        let resolved =
            resolve_command(dir, &command).ok_or(ProcessError::CommandNotFound(command))?;
        Ok(Self::with_command(manifest, resolved, Vec::new()))
    }

    /// An extension run by `command` with extra environment variables (tests, development).
    pub fn with_command(
        manifest: Manifest,
        command: PathBuf,
        env: Vec<(String, String)>,
    ) -> Arc<Self> {
        Self::build(manifest, command, env, MEMORY_SAMPLE_EVERY)
    }

    /// Same, with another memory sampling period (tests).
    pub fn build(
        manifest: Manifest,
        command: PathBuf,
        env: Vec<(String, String)>,
        sample_every: Duration,
    ) -> Arc<Self> {
        Arc::new(Self {
            inner: Arc::new(Inner {
                manifest,
                command,
                env,
                host: OnceLock::new(),
                enabled: AtomicBool::new(false),
                tripped: AtomicBool::new(false),
                breaker: Mutex::new(Breaker::default()),
                proc: tokio::sync::Mutex::new(None),
                sample_every,
            }),
        })
    }

    /// The pid of the running process, if any.
    pub async fn pid(&self) -> Option<u32> {
        let g = self.inner.proc.lock().await;
        g.as_ref()
            .filter(|r| !r.exited.load(Ordering::SeqCst))
            .map(|r| r.pid)
    }

    pub fn is_tripped(&self) -> bool {
        self.inner.tripped.load(Ordering::SeqCst)
    }

    /// Calls `method` on the extension, starting it when needed.
    pub async fn call(&self, method: &str, params: Value) -> Result<Value, CallError> {
        self.inner.call(method, params).await
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum CallError {
    Tripped,
    Disabled,
    Failed(String),
}

impl IntoResponse for CallError {
    fn into_response(self) -> Response {
        match self {
            CallError::Tripped => (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(json!({"error": "extension_tripped"})),
            )
                .into_response(),
            CallError::Disabled => (
                StatusCode::CONFLICT,
                Json(json!({"error": "extension_disabled"})),
            )
                .into_response(),
            CallError::Failed(m) => (
                StatusCode::BAD_GATEWAY,
                Json(json!({"error": "extension_failed", "message": m})),
            )
                .into_response(),
        }
    }
}

impl Inner {
    fn idle(&self) -> Duration {
        Duration::from_secs(self.manifest.resources.idle_shutdown_s.max(1) as u64)
    }

    fn memory_limit(&self) -> u64 {
        (self.manifest.resources.max_memory_mb as u64) << 20
    }

    async fn call(self: &Arc<Self>, method: &str, params: Value) -> Result<Value, CallError> {
        let client = self.ensure().await?;
        client.call(method, params).await.map_err(CallError::Failed)
    }

    /// The running process, started when needed.
    async fn ensure(self: &Arc<Self>) -> Result<Arc<RpcClient>, CallError> {
        if self.tripped.load(Ordering::SeqCst) {
            return Err(CallError::Tripped);
        }
        if !self.enabled.load(Ordering::SeqCst) {
            return Err(CallError::Disabled);
        }
        let mut g = self.proc.lock().await;
        if let Some(r) = g.as_ref()
            && !r.exited.load(Ordering::SeqCst)
        {
            *r.last_used.lock() = Instant::now();
            return Ok(Arc::clone(&r.client));
        }
        *g = None;
        let host = self.host.get().cloned().ok_or(CallError::Disabled)?;
        let mut child = Command::new(&self.command)
            .envs(self.env.iter().cloned())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| {
                CallError::Failed(format!("cannot start {}: {e}", self.command.display()))
            })?;
        let pid = child.id().unwrap_or(0);
        let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
            return Err(CallError::Failed("no stdio".into()));
        };
        let client = RpcClient::start(stdin, stdout, host.clone());
        let running = Running {
            client: Arc::clone(&client),
            pid,
            last_used: Arc::new(Mutex::new(Instant::now())),
            kill: CancellationToken::new(),
            expected: Arc::new(AtomicBool::new(false)),
            failed: Arc::new(AtomicBool::new(false)),
            exited: Arc::new(AtomicBool::new(false)),
        };
        tracing::info!(extension = host.ext_id(), pid, "extension_process_started");
        tokio::spawn(Arc::clone(self).watch(child, running.share()));
        let init = json!({
            "core_version": env!("CARGO_PKG_VERSION"),
            "ext_id": host.ext_id(),
            "data_dir": host.data_dir(),
        });
        match client.call("initialize", init).await {
            Ok(_) => {
                *g = Some(running);
                Ok(client)
            }
            Err(e) => {
                // A process that exited is counted by its watcher; one that does not answer
                // is killed and counted here.
                if !running.exited.load(Ordering::SeqCst) && e.contains("timed out") {
                    running.failed.store(true, Ordering::SeqCst);
                }
                running.kill.cancel();
                Err(CallError::Failed(format!("initialize: {e}")))
            }
        }
    }

    /// Waits for the process to end; ends it when idle, over its memory limit, or asked.
    async fn watch(self: Arc<Self>, mut child: Child, r: Running) {
        let tick = self.sample_every.min(Duration::from_millis(500));
        let mut last_sample = Instant::now();
        let idle = self.idle();
        loop {
            tokio::select! {
                _ = child.wait() => break,
                _ = r.kill.cancelled() => {
                    if r.expected.load(Ordering::SeqCst) && !r.failed.load(Ordering::SeqCst) {
                        let _ = tokio::time::timeout(
                            Duration::from_secs(1),
                            r.client.call("shutdown", Value::Null),
                        )
                        .await;
                    }
                    let _ = child.kill().await;
                    break;
                }
                _ = tokio::time::sleep(tick) => {
                    if r.last_used.lock().elapsed() >= idle {
                        r.expected.store(true, Ordering::SeqCst);
                        r.kill.cancel();
                        continue;
                    }
                    if last_sample.elapsed() >= self.sample_every {
                        last_sample = Instant::now();
                        if memory_bytes(r.pid).is_some_and(|b| b > self.memory_limit()) {
                            tracing::warn!(extension = %self.manifest.id, pid = r.pid, "extension_memory_limit");
                            r.failed.store(true, Ordering::SeqCst);
                            r.kill.cancel();
                        }
                    }
                }
            }
        }
        r.exited.store(true, Ordering::SeqCst);
        let failure = r.failed.load(Ordering::SeqCst) || !r.expected.load(Ordering::SeqCst);
        tracing::info!(extension = %self.manifest.id, pid = r.pid, failure, "extension_process_ended");
        {
            let mut g = self.proc.lock().await;
            if g.as_ref().is_some_and(|x| x.pid == r.pid) {
                *g = None;
            }
        }
        if failure {
            self.record_failure();
        }
    }

    fn record_failure(&self) {
        if self.breaker.lock().record_failure(Instant::now()) == Trip::Tripped
            && !self.tripped.swap(true, Ordering::SeqCst)
        {
            tracing::warn!(extension = %self.manifest.id, "extension_tripped");
            if let Some(h) = self.host.get() {
                h.notify(
                    "extension_tripped",
                    &format!("{} stopped after repeated crashes.", self.manifest.name),
                );
            }
        }
    }

    /// Ends the process, if any (disable, daemon shutdown).
    async fn end(&self) {
        if let Some(r) = self.proc.lock().await.take() {
            r.expected.store(true, Ordering::SeqCst);
            r.kill.cancel();
        }
    }
}

impl Running {
    fn share(&self) -> Running {
        Running {
            client: Arc::clone(&self.client),
            pid: self.pid,
            last_used: Arc::clone(&self.last_used),
            kill: self.kill.clone(),
            expected: Arc::clone(&self.expected),
            failed: Arc::clone(&self.failed),
            exited: Arc::clone(&self.exited),
        }
    }
}

#[derive(Deserialize)]
struct RenderQuery {
    #[serde(default)]
    platform: Option<String>,
}

#[derive(Deserialize, Default)]
struct ActionBody {
    #[serde(default)]
    contribution_id: Option<String>,
    #[serde(default)]
    values: Option<Value>,
}

async fn ui(
    State(inner): State<Arc<Inner>>,
    UrlPath(contribution): UrlPath<String>,
    Query(q): Query<RenderQuery>,
) -> Result<Json<Value>, CallError> {
    let params = json!({"contribution_id": contribution, "platform": q.platform});
    inner.call("ui.render", params).await.map(Json)
}

async fn action(
    State(inner): State<Arc<Inner>>,
    UrlPath(action): UrlPath<String>,
    body: Option<Json<ActionBody>>,
) -> Result<Json<Value>, CallError> {
    let b = body.map(|Json(b)| b).unwrap_or_default();
    let params = json!({
        "contribution_id": b.contribution_id,
        "action_id": action,
        "values": b.values.unwrap_or_else(|| json!({})),
    });
    inner.call("action.invoke", params).await.map(Json)
}

async fn state(State(inner): State<Arc<Inner>>) -> Result<Json<Value>, CallError> {
    inner.call("state", Value::Null).await.map(Json)
}

impl Extension for ProcessExtension {
    fn manifest(&self) -> &Manifest {
        &self.inner.manifest
    }

    fn router(&self, host: HostHandle) -> Option<Router> {
        let _ = self.inner.host.set(host);
        Some(
            Router::new()
                .route("/ui/{contribution}", get(ui))
                .route("/actions/{action}", post(action))
                .route("/state", get(state))
                .with_state(Arc::clone(&self.inner)),
        )
    }

    fn start(&self, host: HostHandle, _cancel: CancellationToken) {
        let _ = self.inner.host.set(host);
        self.inner.enabled.store(true, Ordering::SeqCst);
    }

    fn stop(&self) {
        let inner = &self.inner;
        inner.enabled.store(false, Ordering::SeqCst);
        // Off then on is the "Restart" of a tripped extension.
        inner.tripped.store(false, Ordering::SeqCst);
        inner.breaker.lock().reset();
        match tokio::runtime::Handle::try_current() {
            Ok(h) => {
                let inner = Arc::clone(inner);
                h.spawn(async move { inner.end().await });
            }
            Err(_) => {
                if let Ok(mut g) = inner.proc.try_lock()
                    && let Some(r) = g.take()
                {
                    r.expected.store(true, Ordering::SeqCst);
                    r.kill.cancel();
                }
            }
        }
    }

    fn on_approval(&self, request_id: &str, approved: bool) {
        let Ok(h) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let inner = Arc::clone(&self.inner);
        let params = json!({
            "seq": 0,
            "event": {"type": "approval.resolved", "request_id": request_id, "approved": approved},
        });
        h.spawn(async move {
            if let Err(e) = inner.call("event", params).await {
                tracing::warn!(extension = %inner.manifest.id, error = ?e, "extension_approval_not_delivered");
            }
        });
    }

    fn run_state(&self, enabled: bool) -> &'static str {
        if self.inner.tripped.load(Ordering::SeqCst) {
            "tripped"
        } else if enabled {
            "running"
        } else {
            "stopped"
        }
    }
}
