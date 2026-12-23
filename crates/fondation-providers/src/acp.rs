//! Generic ACP adapter (JSON-RPC 2.0 over stdio: Antigravity, OpenCode, Kiro, Pi, Gemini).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_protocol::{
    ModelDescriptor, ProviderCapabilities, RuntimeMode, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::BufReader;
use tokio::sync::mpsc;

use super::*;

pub struct AcpStdioAdapter {
    id: String,
    label: String,
    command: String,
    pub(crate) args: Vec<String>,
    /// `FONDATION_CREDENTIAL_ENV=<NAME>` in the config args: the agent needs this key in the
    /// daemon environment before it can load models.
    credential_env: Option<String>,
    /// `FONDATION_SETUP_FILE=<path>` in the config args: the agent is set up outside the app
    /// (its own login writes this file); until then the app says "No in-app sign-in advertised".
    setup_file: Option<String>,
    running_pids: Mutex<HashMap<String, u32>>,
    /// Model list the agent publishes in `session/new`, read at the health
    /// check and refreshed every 10 minutes in the background. `Some((_, None))`: probed, no list.
    #[allow(clippy::type_complexity)]
    catalog: Arc<Mutex<Option<(std::time::Instant, Option<acp_models::AcpModelCatalog>)>>>,
    probing: Arc<std::sync::atomic::AtomicBool>,
    /// Last probe that did not open a session: `signin` (the agent asked for a sign-in) or
    /// `unresponsive`, with the Unix time of the last listing that worked.
    probe_state: Arc<Mutex<ProbeState>>,
    /// Serializes forced refreshes so two "Refresh models" taps run one probe.
    refresh_lock: Arc<tokio::sync::Mutex<()>>,
    /// Permission requests of running turns waiting for the user.
    permissions: acp_permissions::AcpPermissionRegistry,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct ProbeState {
    failure: Option<&'static str>,
    listed_at: Option<u64>,
    /// The agent takes HTTP MCP servers, as its last `initialize` said: needed for the
    /// Fondation tools, so for a coordinator chat (#12). `None`: not asked yet.
    mcp_http: Option<bool>,
}

pub(crate) fn unix_now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Folders where provider CLIs are commonly installed, searched after `PATH`: a daemon started by
/// launchd has a minimal PATH, and a login-shell PATH can miss tool-specific folders.
pub fn common_bin_dirs() -> Vec<PathBuf> {
    let home = fondation_platform::paths::home_dir().unwrap_or_default();
    #[cfg(windows)]
    {
        // Claude Code's native installer, npm's global folder, then the other usual places.
        let var = |k: &str| {
            std::env::var_os(k)
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
        };
        let mut dirs = vec![home.join(".local").join("bin")];
        dirs.extend(var("APPDATA").map(|d| d.join("npm")));
        dirs.extend(var("LOCALAPPDATA").map(|d| d.join("Programs").join("claude")));
        dirs.extend(var("ProgramFiles").map(|d| d.join("nodejs")));
        for d in [".bun", ".cargo", ".deno", ".volta"] {
            dirs.push(home.join(d).join("bin"));
        }
        dirs.retain(|d| d.is_absolute());
        dirs
    }
    #[cfg(not(windows))]
    {
        unix_bin_dirs(&home)
    }
}

#[cfg(not(windows))]
fn unix_bin_dirs(home: &Path) -> Vec<PathBuf> {
    let mut dirs = vec![
        home.join(".local/bin"),
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/usr/local/bin"),
        home.join(".bun/bin"),
        home.join(".opencode/bin"),
        home.join(".npm-global/bin"),
        home.join(".cargo/bin"),
        home.join(".volta/bin"),
        home.join("Library/pnpm"),
        home.join(".deno/bin"),
    ];
    dirs.retain(|d| d.is_absolute());
    dirs
}

#[cfg_attr(windows, allow(dead_code))]
pub(crate) fn is_executable(p: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(p).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    }
    #[cfg(not(unix))]
    {
        p.is_file()
    }
}

/// Full path of a provider binary: an existing path as is (`~/` expanded), else the first
/// executable of that name on `PATH`, then in [`common_bin_dirs`]. None: not installed.
pub fn resolve_binary(cmd: &str) -> Option<PathBuf> {
    let cmd = cmd.trim();
    if cmd.is_empty() {
        return None;
    }
    let expanded = match fondation_platform::paths::strip_home_prefix(cmd) {
        Some(rest) => fondation_platform::paths::home_dir().map(|h| h.join(rest))?,
        None => PathBuf::from(cmd),
    };
    if expanded.components().count() > 1 || expanded.is_absolute() {
        // Windows: `C:\npm\codex` is npm's `sh` script; `codex.exe` or `codex.cmd` is the one.
        #[cfg(windows)]
        return crate::agent_process::existing_windows(&expanded);
        #[cfg(not(windows))]
        return is_executable(&expanded).then_some(expanded);
    }
    let path_dirs: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).collect())
        .unwrap_or_default();
    // Windows: an empty or relative entry (`;;`, `.`) would search the current folder.
    #[cfg(windows)]
    let path_dirs = windows_path_dirs(path_dirs);
    let dirs = path_dirs.into_iter().chain(common_bin_dirs());
    // Windows: `<name>.exe` in any folder, then `<name>.cmd`; a name given with its extension
    // is looked up as is.
    #[cfg(windows)]
    {
        let dirs: Vec<PathBuf> = dirs.collect();
        if Path::new(cmd).extension().is_some() {
            return dirs.iter().map(|d| d.join(cmd)).find(|p| p.is_file());
        }
        crate::agent_process::find_windows(cmd, &dirs)
    }
    #[cfg(not(windows))]
    dirs.map(|d| d.join(cmd)).find(|p| is_executable(p))
}

/// The absolute entries of a Windows `PATH`.
#[cfg(windows)]
fn windows_path_dirs(dirs: Vec<PathBuf>) -> Vec<PathBuf> {
    dirs.into_iter().filter(|d| d.is_absolute()).collect()
}

/// What to spawn for `bin`: its resolved path, else the name as given (the spawn error then says
/// it is missing).
pub fn exe(bin: &Path) -> PathBuf {
    resolve_binary(&bin.to_string_lossy()).unwrap_or_else(|| bin.to_path_buf())
}

/// Binary and arguments an ACP driver kind runs when its config names no binary
/// (`opencode`, `gemini`, `cursor`...: Fondation runs them over ACP).
pub fn acp_defaults(driver_kind: &str) -> Option<(&'static str, &'static [&'static str])> {
    Some(match driver_kind {
        "opencode" => ("opencode", &["acp"]),
        "gemini" => ("gemini", &["--acp"]),
        "kiro" => ("kiro-cli", &["acp"]),
        _ => return None,
    })
}

/// Product of an ACP binary for its logo: `opencode`, `gemini`, `kiro`, `qwen`, `goose`, `pi`...
pub fn acp_brand(command: &str) -> Option<String> {
    let bin = std::path::Path::new(command)
        .file_name()?
        .to_string_lossy()
        .to_lowercase();
    let known = [
        ("opencode", "opencode"),
        ("gemini", "gemini"),
        ("kiro", "kiro"),
        ("qwen", "qwen"),
        ("goose", "goose"),
        ("cursor", "cursor"),
        ("kimi", "kimi"),
        ("claude", "claude"),
        ("codex", "codex"),
        ("antigravity", "antigravity"),
        ("agy", "antigravity"),
        ("grok", "grok"),
        ("muse", "muse"),
        ("auggie", "augment"),
        ("pi", "pi"),
    ];
    known
        .iter()
        .find(|(k, _)| {
            if *k == "pi" {
                bin == "pi" || bin.starts_with("pi-")
            } else {
                bin.starts_with(k)
            }
        })
        .map(|(_, v)| v.to_string())
}

impl AcpStdioAdapter {
    /// OpenCode `agent` descriptor: primary agents `build` (default) and `plan`, exposed by
    /// `opencode acp` as session modes. Other ACP agents have none.
    pub fn agents(&self) -> Vec<String> {
        let bin = std::path::Path::new(&self.command)
            .file_name()
            .map(|f| f.to_string_lossy().to_lowercase())
            .unwrap_or_default();
        if bin.starts_with("opencode") {
            vec!["build".into(), "plan".into()]
        } else {
            vec![]
        }
    }

    pub fn new(
        id: impl Into<String>,
        label: impl Into<String>,
        command: impl Into<String>,
        args: Vec<String>,
    ) -> Self {
        let take = |key: &str| {
            args.iter()
                .find_map(|a| a.strip_prefix(key))
                .map(str::to_string)
                .filter(|v| !v.is_empty())
        };
        let credential_env = take("FONDATION_CREDENTIAL_ENV=");
        let setup_file = take("FONDATION_SETUP_FILE=");
        let command: String = command.into();
        // Gemini CLI renamed `--experimental-acp` to `--acp` (the old flag is deprecated).
        let gemini = acp_brand(&command).as_deref() == Some("gemini");
        let args = args
            .into_iter()
            .filter(|a| {
                !a.starts_with("FONDATION_CREDENTIAL_ENV=")
                    && !a.starts_with("FONDATION_SETUP_FILE=")
            })
            .map(|a| {
                if gemini && a == "--experimental-acp" {
                    "--acp".to_string()
                } else {
                    a
                }
            })
            .collect();
        Self {
            id: id.into(),
            label: label.into(),
            command,
            args,
            credential_env,
            setup_file,
            running_pids: Mutex::new(HashMap::new()),
            catalog: Arc::new(Mutex::new(None)),
            probing: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            probe_state: Arc::new(Mutex::new(ProbeState::default())),
            refresh_lock: Arc::new(tokio::sync::Mutex::new(())),
            permissions: Default::default(),
        }
    }

    /// The published catalog, when it is a real list (more than one model).
    pub fn model_catalog(&self) -> Option<acp_models::AcpModelCatalog> {
        self.catalog
            .lock()
            .as_ref()
            .and_then(|(_, c)| c.clone())
            .filter(|c| c.advertises())
    }

    /// Probes the agent's model list: inline the first time, in the background once it is older
    /// than 10 minutes. One probe at a time.
    async fn refresh_catalog(&self) {
        use std::sync::atomic::Ordering;
        let state = self
            .catalog
            .lock()
            .as_ref()
            .map(|(at, _)| at.elapsed() < std::time::Duration::from_secs(600));
        if state == Some(true) || self.probing.swap(true, Ordering::SeqCst) {
            return;
        }
        let job = Self::probe_job(
            self.command.clone(),
            self.args.clone(),
            self.catalog.clone(),
            self.probe_state.clone(),
            self.probing.clone(),
        );
        if state.is_none() {
            job.await;
        } else {
            tokio::spawn(job);
        }
    }

    #[allow(clippy::type_complexity)]
    /// One probe: stores the catalog, or keeps the last good list when this one failed, and records
    /// why it failed (`signin`, `unresponsive`).
    async fn probe_job(
        command: String,
        args: Vec<String>,
        catalog: Arc<Mutex<Option<(std::time::Instant, Option<acp_models::AcpModelCatalog>)>>>,
        probe_state: Arc<Mutex<ProbeState>>,
        probing: Arc<std::sync::atomic::AtomicBool>,
    ) {
        let dir = std::env::temp_dir().join("fondation-acp-probe");
        let _ = std::fs::create_dir_all(&dir);
        let (outcome, mcp_http) = acp_models::probe_with_mcp(&command, &args, &dir).await;
        let (found, failure) = match outcome {
            acp_models::ProbeOutcome::Session(c) => (c, None),
            acp_models::ProbeOutcome::SignIn => (None, Some("signin")),
            acp_models::ProbeOutcome::NoReply => (None, Some("unresponsive")),
        };
        {
            let mut st = probe_state.lock();
            st.failure = failure;
            if mcp_http.is_some() {
                st.mcp_http = mcp_http;
            }
            if failure.is_none() {
                st.listed_at = Some(unix_now());
            }
        }
        let mut slot = catalog.lock();
        // A failed refresh keeps the last good list, except after a sign-in request: the
        // agent cannot run a turn until it is signed in.
        let keep = found.is_none()
            && failure != Some("signin")
            && slot.as_ref().is_some_and(|(_, c)| c.is_some());
        if keep {
            if let Some((at, _)) = slot.as_mut() {
                *at = std::time::Instant::now();
            }
        } else {
            *slot = Some((std::time::Instant::now(), found));
        }
        drop(slot);
        probing.store(false, std::sync::atomic::Ordering::SeqCst);
    }

    /// `true` when the agent binary resolves (daemon PATH, then the usual install folders).
    async fn installed(&self) -> bool {
        resolve_binary(&self.command).is_some()
    }

    /// `signin` when the last probe was refused for a missing sign-in.
    fn needs_sign_in(&self) -> bool {
        self.probe_state.lock().failure == Some("signin") && self.model_catalog().is_none()
    }

    /// What is still missing before the agent can list models, if anything.
    pub fn missing_auth(&self) -> Option<&'static str> {
        if let Some(name) = &self.credential_env
            && std::env::var(name)
                .map(|v| v.trim().is_empty())
                .unwrap_or(true)
        {
            return Some("credentials");
        }
        if let Some(path) = &self.setup_file
            && !std::path::Path::new(path).exists()
        {
            return Some("external");
        }
        None
    }
}

#[async_trait]
impl ProviderAdapter for AcpStdioAdapter {
    fn running_pid(&self, thread_id: &str) -> Option<u32> {
        self.running_pids.lock().get(thread_id).copied()
    }

    fn instance_id(&self) -> &str {
        &self.id
    }
    fn label(&self) -> &str {
        &self.label
    }
    fn driver_kind(&self) -> &str {
        "acp"
    }
    fn brand(&self) -> Option<String> {
        acp_brand(&self.command)
    }
    fn binary(&self) -> Option<String> {
        Some(
            resolve_binary(&self.command)
                .map(|p| p.display().to_string())
                .unwrap_or_else(|| self.command.clone()),
        )
    }
    fn model_source(&self) -> Option<(String, Option<u64>)> {
        if self.missing_auth().is_some() {
            return None;
        }
        let st = self.probe_state.lock().clone();
        let source = if self.model_catalog().is_some() {
            "agent"
        } else {
            st.failure.unwrap_or("default")
        };
        Some((source.to_string(), st.listed_at))
    }
    async fn refresh_models(&self) {
        if self.missing_auth().is_some() || !self.installed().await {
            return;
        }
        let _guard = self.refresh_lock.lock().await;
        // Wait for a background probe already running, then probe again past the cache.
        while self.probing.swap(true, std::sync::atomic::Ordering::SeqCst) {
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        }
        Self::probe_job(
            self.command.clone(),
            self.args.clone(),
            self.catalog.clone(),
            self.probe_state.clone(),
            self.probing.clone(),
        )
        .await;
    }
    fn default_model(&self) -> Option<String> {
        // The session's current model is the default of a published list.
        self.model_catalog()
            .and_then(|c| c.current.filter(|m| c.models.iter().any(|x| &x.id == m)))
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        if self.missing_auth().is_some() || self.needs_sign_in() {
            return vec![];
        }
        if let Some(c) = self.model_catalog() {
            return acp_models::descriptors(&c, &self.agents());
        }
        vec![ModelDescriptor {
            id: "acp-default".into(),
            label: format!("{} (ACP Default)", self.label),
            context_window: 200_000,
            supports_reasoning: true,
            // No `fastMode` descriptor for ACP agents, so the speed switch is hidden.
            supports_fast_mode: false,
            agents: self.agents(),
            options: vec![],
            ..Default::default()
        }]
    }
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_resume_session: true,
            can_stream_reasoning: true,
            can_inject_mcp: self.probe_state.lock().mcp_http == Some(true),
            supported_runtime_modes: vec![RuntimeMode::Supervised, RuntimeMode::FullAccess],
            ..Default::default()
        }
    }
    async fn health_check(&self) -> (bool, Option<String>) {
        let ok = self.installed().await;
        if ok && self.missing_auth().is_none() {
            self.refresh_catalog().await;
        }
        (ok, if ok { Some("acp-v1".into()) } else { None })
    }
    fn auth_required(&self) -> Option<String> {
        self.missing_auth()
            .or_else(|| self.needs_sign_in().then_some("external"))
            .map(str::to_string)
    }
    async fn run_turn(
        &self,
        mut req: TurnRequest,
        tx: mpsc::Sender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let (mut child, tree) = crate::agent_process::spawn_agent(
            crate::agent_process::agent_command(Path::new(&self.command))
                .args(&self.args)
                .envs(req.env.iter().cloned())
                .current_dir(&req.cwd)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .kill_on_drop(true),
        )
        .map_err(|e| ProviderError::Unavailable(e.to_string()))?;
        // Drained in the background: a crash shows its tail, a chatty agent never blocks.
        let stderr_task = child
            .stderr
            .take()
            .map(|e| tokio::spawn(claude_session::read_stderr_tail(e)));
        if let Some(pid) = child.id() {
            self.running_pids.lock().insert(req.thread_id.clone(), pid);
        }
        let stdin: claude_permissions::SharedStdin =
            Arc::new(tokio::sync::Mutex::new(child.stdin.take()));

        let _ = tx
            .send(ProviderEvent::TurnStarted {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
            })
            .await;

        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let mut acc = String::new();
        let ending = match child.stdout.take() {
            Some(stdout) => {
                self.acp_session(&mut req, &stdin, stdout, &msg_id, &mut acc, &tx)
                    .await
            }
            None => AcpEnding::Exited,
        };

        // One exit path for every ending: text closed, process stopped, pid and cards cleared.
        if !acc.is_empty() {
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
                    id: msg_id,
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now_ms(),
                    updated_at_ms: now_ms(),
                    kind: TurnItemKind::AssistantMessage {
                        text: acc,
                        streaming: false,
                    },
                }))
                .await;
        }
        let status = stop_child_gracefully(&mut child, &stdin).await;
        let stderr_tail = bounded_stderr_tail(stderr_task).await;
        self.running_pids.lock().remove(&req.thread_id);
        let gone = self.permissions.drain_thread(&req.thread_id);
        close_question_items(
            gone.into_iter()
                .map(|p| p.item)
                .chain(self.permissions.take_closed(&req.thread_id)),
            &tx,
        )
        .await;
        let failure = match ending {
            AcpEnding::Completed => None,
            AcpEnding::Failed {
                code,
                message,
                detail,
            } => Some((code, message, detail)),
            AcpEnding::Exited => {
                let f = acp_exit_failure(&self.label, status.and_then(|s| s.code()), &stderr_tail);
                Some((f.code, f.message, f.detail))
            }
        };
        tree.finish(failure.is_none());
        match failure {
            None => {
                let _ = tx
                    .send(ProviderEvent::TurnCompleted {
                        thread_id: req.thread_id,
                        run_id: req.run_id,
                    })
                    .await;
            }
            Some((code, message, detail)) => {
                tracing::warn!(thread_id = %req.thread_id, code = %code, "acp turn failed: {message}");
                let tail = stderr_tail.trim();
                let detail = match (detail, tail.is_empty()) {
                    (Some(d), false) => Some(format!("{d}\nstderr (last lines):\n{tail}")),
                    (Some(d), true) => Some(d),
                    (None, false) => Some(tail.to_string()),
                    (None, true) => None,
                };
                let _ = tx
                    .send(ProviderEvent::TurnFailed {
                        thread_id: req.thread_id,
                        run_id: req.run_id,
                        code,
                        message,
                        detail,
                    })
                    .await;
            }
        }
        Ok(())
    }

    async fn resolve_request(
        &self,
        _thread_id: &str,
        request_id: &str,
        approved: bool,
        text: Option<String>,
    ) -> Result<(), ProviderError> {
        let Some(p) = self.permissions.take(request_id) else {
            return Ok(());
        };
        let session = text.as_deref() == Some(acp_permissions::APPROVE_SESSION_TEXT);
        let result = acp_permissions::decision_result(&p.params, approved, session);
        claude_permissions::write_line(
            &p.stdin,
            &acp_permissions::response_line(&p.rpc_id, result),
        )
        .await;
        Ok(())
    }

    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError> {
        // Open permission requests are answered `cancelled` so the agent never waits on them;
        // their cards close when the turn ends.
        let open = self.permissions.drain_thread(thread_id);
        for p in &open {
            claude_permissions::write_line(
                &p.stdin,
                &acp_permissions::response_line(&p.rpc_id, acp_permissions::cancelled_result()),
            )
            .await;
        }
        self.permissions
            .park_closed(open.into_iter().map(|p| p.item));
        // The pid stays registered until the process exits (end of `run_turn`), so a process that
        // ignores SIGTERM can still be force-stopped.
        let pid = { self.running_pids.lock().get(thread_id).copied() };
        if let Some(pid) = pid {
            crate::agent_process::stop(pid, true).await;
        }
        Ok(())
    }

    async fn force_stop(&self, thread_id: &str) -> Result<(), ProviderError> {
        let pid = { self.running_pids.lock().remove(thread_id) };
        if let Some(pid) = pid {
            crate::agent_process::stop(pid, false).await;
        }
        Ok(())
    }
}

/// How a provider process ended its turn, for the single exit path of ACP turns.
pub(crate) enum AcpEnding {
    /// The agent answered `session/prompt`.
    Completed,
    /// The agent refused a request or the turn: shown as is.
    Failed {
        code: String,
        message: String,
        detail: Option<String>,
    },
    /// Output stopped before the prompt's answer (crash, closed pipe).
    Exited,
}

impl AcpEnding {
    fn failed(code: &str, message: String, detail: Option<String>) -> Self {
        Self::Failed {
            code: code.into(),
            message,
            detail,
        }
    }
}

/// An ACP agent that stopped before answering the prompt: its exit code and last stderr line.
pub fn acp_exit_failure(label: &str, exit_code: Option<i32>, stderr_tail: &str) -> CodexFailure {
    let f = codex_exit_failure(exit_code, stderr_tail);
    CodexFailure {
        message: f.message.replacen("Codex", label, 1),
        ..f
    }
}

/// Message of a JSON-RPC error answer.
pub(crate) fn rpc_error_text(v: &Value) -> String {
    let e = v.get("error");
    let msg = e
        .and_then(|e| e.get("message"))
        .and_then(Value::as_str)
        .unwrap_or("no message");
    match e.and_then(|e| e.get("data")).filter(|d| !d.is_null()) {
        Some(d) => format!("{msg} ({d})"),
        None => msg.to_string(),
    }
}

/// How long a provider whose stdin was closed gets to exit (and persist its session) before
/// it is killed.
pub(crate) const CHILD_EXIT_GRACE: std::time::Duration = std::time::Duration::from_secs(3);

/// Ends a provider process: stdin closed first so it can save its session and exit, then a
/// bounded wait, then the process is killed, alone: what it left running is the turn's end to
/// decide ([`crate::agent_process::AgentTree::finish`]). Returns the exit status when it exited on its own.
pub(crate) async fn stop_child_gracefully(
    child: &mut tokio::process::Child,
    stdin: &claude_permissions::SharedStdin,
) -> Option<std::process::ExitStatus> {
    claude_permissions::close(stdin).await;
    match tokio::time::timeout(CHILD_EXIT_GRACE, child.wait()).await {
        Ok(status) => status.ok(),
        Err(_) => {
            crate::agent_process::kill_agent(child).await;
            None
        }
    }
}

/// The stderr tail of a reader task, waiting at most 2 seconds (a grandchild may keep the pipe).
pub(crate) async fn bounded_stderr_tail(task: Option<tokio::task::JoinHandle<String>>) -> String {
    match task {
        Some(mut t) => tokio::time::timeout(std::time::Duration::from_secs(2), &mut t)
            .await
            .ok()
            .and_then(Result::ok)
            .unwrap_or_else(|| {
                t.abort();
                String::new()
            }),
        None => String::new(),
    }
}

/// Writes one JSON-RPC message; `false` when the agent's stdin is gone.
pub(crate) async fn acp_write(stdin: &claude_permissions::SharedStdin, msg: &Value) -> bool {
    claude_permissions::write_line(stdin, &format!("{msg}\n")).await;
    stdin.lock().await.is_some()
}

impl AcpStdioAdapter {
    /// The JSON-RPC exchange of one ACP turn: initialize, session load or new, model and mode,
    /// prompt. Streams the answer into `acc` (row `msg_id`) and says how it ended; the caller
    /// stops the process and sends the turn's end.
    async fn acp_session(
        &self,
        req: &mut TurnRequest,
        stdin: &claude_permissions::SharedStdin,
        stdout: tokio::process::ChildStdout,
        msg_id: &str,
        acc: &mut String,
        tx: &mpsc::Sender<ProviderEvent>,
    ) -> AcpEnding {
        let init = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": { "name": "fondation-ultra", "version": "0.1.0" }
            }
        });
        // A dead agent must fail the turn, not leave it waiting for an answer.
        if !acp_write(stdin, &init).await {
            return AcpEnding::Exited;
        }

        let mut reader = BufReader::new(stdout);
        let mut line_buf = Vec::new();
        let mut skipped = 0usize;
        let mut skipped_shown = 0usize;
        // A tool call or plan came after the last message chunk (see `acp_models::append_answer_chunk`).
        let mut text_break = false;
        let mut acp_session: Option<String> = None;
        // An `opencode/retry` notice is shown until the first answer text arrives.
        let mut retrying = false;
        // Requests sent between `session/new` and the prompt, one at a time: the model
        // (`session/set_config_option` or `session/set_model`, id 5) then the OpenCode agent
        // (`session/set_mode`, id 4). The prompt (id 3) goes on the last reply.
        let mut pre_prompt: std::collections::VecDeque<Value> = Default::default();
        let mut waiting: Option<Value> = None;
        // Continuity: the thread's ACP session is loaded (`session/load`, the agent replays it and
        // keeps the context) when the agent supports it; a fresh session gets the conversation.
        let mut loading: Option<String> = None;
        // A new session (no `session/load`): it gets the session notes before the prompt.
        let mut fresh_session = false;
        let mut mcp_http = false;
        let turn_model = req
            .model_id
            .as_deref()
            .map(|m| m.rsplit('|').next().unwrap_or(m).trim().to_string())
            .unwrap_or_default();
        let label = self.label.clone();
        let (thread_id, run_id) = (req.thread_id.clone(), req.run_id.clone());
        let notice = |message: String| {
            let now = now_ms();
            ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id: run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::SystemNotice {
                    level: "warning".into(),
                    message,
                },
            })
        };

        // Lossy and bounded: one bad line must not stop the read and strand the process.
        while let Ok(Some(line)) = line_reader::next_line_counted(
            &mut reader,
            &mut line_buf,
            line_reader::MAX_LINE_BYTES,
            &mut skipped,
        )
        .await
        {
            if skipped > skipped_shown {
                skipped_shown = skipped;
                let _ = tx.send(oversized_line_notice(req, &label)).await;
            }
            let Ok(v) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = v.get("method").and_then(Value::as_str);
            // A request of the agent (it waits for the answer): permissions become cards,
            // anything else is refused at once so the agent never waits on it.
            if let (Some(method), Some(rpc_id)) = (method, v.get("id")) {
                self.on_agent_request(req, method, rpc_id, &v, stdin, tx)
                    .await;
                continue;
            }
            let reply_to_waiting =
                method.is_none() && waiting.is_some() && v.get("id") == waiting.as_ref();
            let is_reply = |id: i64| method.is_none() && v.get("id") == Some(&json!(id));
            if is_reply(1) {
                if v.get("error").is_some() {
                    return AcpEnding::failed(
                        "provider_error",
                        format!("{label} refused to start: {}", rpc_error_text(&v)),
                        None,
                    );
                }
                mcp_http = v.pointer("/result/agentCapabilities/mcpCapabilities/http")
                    == Some(&json!(true));
                self.probe_state.lock().mcp_http = Some(mcp_http);
                let can_load =
                    v.pointer("/result/agentCapabilities/loadSession") == Some(&json!(true));
                let mcp = if mcp_http {
                    session_mcp::acp_servers(&req.session_mcp.servers)
                } else {
                    json!([])
                };
                let msg = match req
                    .provider_session_id
                    .clone()
                    .filter(|s| !s.is_empty() && can_load)
                {
                    Some(sid) => {
                        loading = Some(sid.clone());
                        json!({ "jsonrpc": "2.0", "id": 2, "method": "session/load",
                                "params": { "sessionId": sid, "cwd": req.cwd.display().to_string(), "mcpServers": mcp } })
                    }
                    None => {
                        with_lost_session_replay(req);
                        fresh_session = true;
                        json!({ "jsonrpc": "2.0", "id": 2, "method": "session/new",
                                "params": { "cwd": req.cwd.display().to_string(), "mcpServers": mcp } })
                    }
                };
                if !acp_write(stdin, &msg).await {
                    return AcpEnding::Exited;
                }
            } else if loading.is_some() && is_reply(2) && v.get("error").is_some() {
                // Session gone on the agent side: a fresh one, with the conversation.
                loading = None;
                with_lost_session_replay(req);
                fresh_session = true;
                let mcp = if mcp_http {
                    session_mcp::acp_servers(&req.session_mcp.servers)
                } else {
                    json!([])
                };
                let msg = json!({ "jsonrpc": "2.0", "id": 2, "method": "session/new",
                                  "params": { "cwd": req.cwd.display().to_string(), "mcpServers": mcp } });
                if !acp_write(stdin, &msg).await {
                    return AcpEnding::Exited;
                }
            } else if acp_session.is_none() && is_reply(2) && v.get("error").is_some() {
                return AcpEnding::failed(
                    "session_failed",
                    format!("{label} could not open a session: {}", rpc_error_text(&v)),
                    None,
                );
            } else if loading.is_some() && method == Some("session/update") {
                // History replayed by `session/load`: already in the thread, not shown again.
                continue;
            } else if (is_reply(2) && acp_session.is_none()) || reply_to_waiting {
                if reply_to_waiting && v.get("error").is_some() {
                    // The turn still runs, on the agent's current model or mode: say so.
                    let what = if waiting == Some(json!(5)) {
                        "model"
                    } else {
                        "mode"
                    };
                    let _ = tx.send(notice(format!(
                        "{label} did not switch to the selected {what}: {}. This turn uses the agent's current {what}.",
                        rpc_error_text(&v)
                    ))).await;
                }
                if acp_session.is_none() {
                    let result = v.get("result").cloned().unwrap_or(Value::Null);
                    let Some(sid) = result
                        .get("sessionId")
                        .and_then(Value::as_str)
                        .map(str::to_string)
                        .or_else(|| loading.take())
                    else {
                        return AcpEnding::failed(
                            "session_failed",
                            format!("{label} opened no session (no session id in its answer)."),
                            Some(v.to_string()),
                        );
                    };
                    loading = None;
                    let _ = tx
                        .send(ProviderEvent::SessionBound {
                            thread_id: req.thread_id.clone(),
                            session_id: sid.clone(),
                        })
                        .await;
                    // The session's own list decides how the model is set.
                    let catalog =
                        acp_models::parse_session_result(&result).or_else(|| self.model_catalog());
                    pre_prompt.extend(acp_models::set_model_request(
                        catalog.as_ref(),
                        &sid,
                        &turn_model,
                        5,
                    ));
                    pre_prompt.extend(acp_set_mode_request(&sid, req.model_options.as_ref(), 4));
                    acp_session = Some(sid);
                }
                if let Some(next) = pre_prompt.pop_front() {
                    waiting = next.get("id").cloned();
                    if !acp_write(stdin, &next).await {
                        return AcpEnding::Exited;
                    }
                    continue;
                }
                waiting = None;
                let Some(sid) = acp_session.clone() else {
                    return AcpEnding::Exited;
                };
                let prompt = json!({
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "session/prompt",
                    "params": {
                        "sessionId": sid,
                        "prompt": [{ "type": "text", "text": acp_prompt_text(req, fresh_session) }]
                    }
                });
                if !acp_write(stdin, &prompt).await {
                    return AcpEnding::Exited;
                }
            } else if is_reply(3) {
                if v.get("error").is_some() {
                    return AcpEnding::failed(
                        "provider_error",
                        format!("{label}: {}", rpc_error_text(&v)),
                        None,
                    );
                }
                if let Some(usage) = turn_usage::acp_usage(&v) {
                    let _ = tx
                        .send(ProviderEvent::TurnUsage {
                            thread_id: req.thread_id.clone(),
                            run_id: req.run_id.clone(),
                            usage,
                        })
                        .await;
                }
                if v.pointer("/result/stopReason").and_then(Value::as_str) == Some("cancelled") {
                    return AcpEnding::failed(
                        "interrupted",
                        format!("{label} stopped the turn."),
                        None,
                    );
                }
                return AcpEnding::Completed;
            } else if method == Some("session/update")
                && let Some(chunk) = v
                    .pointer("/params/update/content/text")
                    .and_then(Value::as_str)
            {
                if retrying {
                    retrying = false;
                    let _ = tx
                        .send(ProviderEvent::ExtensionStatus {
                            thread_id: req.thread_id.clone(),
                            key: acp_models::RETRY_STATUS_KEY.into(),
                            text: String::new(),
                        })
                        .await;
                }
                acp_models::append_answer_chunk(acc, chunk, std::mem::take(&mut text_break));
                let _ = tx
                    .send(ProviderEvent::ItemUpserted(TurnItem {
                        id: msg_id.to_string(),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now_ms(),
                        updated_at_ms: now_ms(),
                        kind: TurnItemKind::AssistantMessage {
                            text: acc.clone(),
                            streaming: true,
                        },
                    }))
                    .await;
            } else if method == Some("session/update") {
                // Title, usage, config, commands, tool calls: the agent is alive even when it is
                // slow to answer (OpenCode reconnecting an MCP server, retrying its model).
                // A tool call or plan between two message chunks: the next text is a new paragraph.
                text_break |= !acc.is_empty() && acp_models::ends_text_segment(&v);
                if let Some(text) = acp_models::retry_status(&v, &label) {
                    retrying = true;
                    let _ = tx
                        .send(ProviderEvent::ExtensionStatus {
                            thread_id: req.thread_id.clone(),
                            key: acp_models::RETRY_STATUS_KEY.into(),
                            text,
                        })
                        .await;
                }
                let _ = tx
                    .send(ProviderEvent::AgentActivity {
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                    })
                    .await;
            }
        }
        AcpEnding::Exited
    }

    /// A JSON-RPC request of the agent. `session/request_permission` opens an approval card
    /// (answered by `resolve_request`), or is allowed at once in Full access; any other method
    /// gets a `-32601` error so the agent never waits.
    async fn on_agent_request(
        &self,
        req: &TurnRequest,
        method: &str,
        rpc_id: &Value,
        v: &Value,
        stdin: &claude_permissions::SharedStdin,
        tx: &mpsc::Sender<ProviderEvent>,
    ) {
        if method != acp_permissions::PERMISSION_METHOD {
            tracing::info!(thread_id = %req.thread_id, method, "acp_agent_request_unsupported");
            claude_permissions::write_line(
                stdin,
                &acp_permissions::method_not_found_line(rpc_id, method),
            )
            .await;
            return;
        }
        let params = v.get("params").cloned().unwrap_or(json!({}));
        if req.runtime_mode == RuntimeMode::FullAccess {
            let result = acp_permissions::decision_result(&params, true, false);
            claude_permissions::write_line(stdin, &acp_permissions::response_line(rpc_id, result))
                .await;
            return;
        }
        let card_id = format!("apr_{}", uuid::Uuid::now_v7().simple());
        let now = now_ms();
        let item = TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now,
            updated_at_ms: now,
            kind: acp_permissions::card_kind(&card_id, &params),
        };
        self.permissions.insert(
            card_id,
            acp_permissions::PendingAcpPermission {
                thread_id: req.thread_id.clone(),
                rpc_id: rpc_id.clone(),
                params,
                stdin: Arc::clone(stdin),
                item: item.clone(),
            },
        );
        let _ = tx
            .send(ProviderEvent::RequestOpened {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                item,
            })
            .await;
    }

    /// Open permission cards of a thread (tests and diagnostics).
    pub fn open_approvals(&self, thread_id: &str) -> usize {
        self.permissions.open_count(thread_id)
    }
}

/// ACP has no system prompt: a new session gets the daemon's session notes (memory tools,
/// browser access...) before the prompt, as Claude and Codex get them as instructions (#15).
fn acp_prompt_text(req: &TurnRequest, fresh_session: bool) -> String {
    let text = req.prompt_text();
    if !fresh_session || req.session_mcp.notes.is_empty() {
        return text;
    }
    format!(
        "<fondation-session-notes>\n{}\n</fondation-session-notes>\n\n{text}",
        req.session_mcp.notes.join("\n\n")
    )
}
