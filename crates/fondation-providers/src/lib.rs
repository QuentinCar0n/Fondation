pub mod acp_items;
pub mod acp_models;
pub mod acp_permissions;
pub mod claude_config_file;
pub mod claude_hooks;
pub mod claude_permissions;
pub mod claude_questions;
pub mod claude_session;
pub mod claude_todos;
pub mod claude_tools;
pub mod codex_approvals;
pub mod codex_items;
pub mod custom_models;
pub mod line_reader;
pub mod model_catalog;
pub mod review_guide_replay;
pub mod secret_arguments;
pub mod session_mcp;
pub mod turn_usage;

pub use session_mcp::{
    MAIL_SERVER_NAME, SessionMcp, SessionMcpServer, SessionMcpStdio, WIDGETS_SERVER_NAME,
    notes_mark,
};
pub use turn_usage::TurnUsage;

/// 96x54 PNG (four colour bands) used by the replay agent's `/image` answer.
const REPLAY_CHART_PNG_B64: &str = "iVBORw0KGgoAAAANSUhEUgAAAGAAAAA2CAYAAAA4T5zSAAAAiklEQVR42u3RMQ0AIAwAsElADJJIOFCBLGShYBjg3dejChp93ayUJ0q1s0vlmKVCgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIEPD3ALJCYI2ax7N6AAAAAElFTkSuQmCC";

use std::path::PathBuf;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_protocol::{
    InteractionMode, ModelDescriptor, ProviderCapabilities, RuntimeMode, TurnItem, TurnModelOptions,
};
use serde_json::{Value, json};
use thiserror::Error;
use tokio::sync::mpsc;

#[derive(Debug, Error)]
pub enum ProviderError {
    #[error("provider unavailable: {0}")]
    Unavailable(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("protocol error: {0}")]
    Protocol(String),
}

/// Input of [`ProviderAdapter::compact_session`].
#[derive(Debug, Clone)]
pub struct CompactionRequest {
    pub thread_id: String,
    pub cwd: PathBuf,
    pub provider_session_id: String,
    pub model_id: Option<String>,
    pub env: Vec<(String, String)>,
}

/// Result of a native compaction. Token counts are `None` when the provider does not report them.
#[derive(Debug, Clone, Default)]
pub struct CompactionOutcome {
    pub tokens_before: Option<u64>,
    pub tokens_after: Option<u64>,
    /// Session id to bind after compaction when the provider forks a new one.
    pub new_session_id: Option<String>,
}

#[derive(Debug, Clone)]
pub struct TurnRequest {
    pub thread_id: String,
    pub run_id: String,
    pub cwd: PathBuf,
    pub text: String,
    pub model_id: Option<String>,
    pub provider_session_id: Option<String>,
    pub runtime_mode: RuntimeMode,
    pub interaction_mode: InteractionMode,
    pub mcp_endpoint_url: Option<String>,
    /// MCP servers and notes injected into this session (`fondation-browser` for agent browser
    /// access). Empty when nothing is enabled. See [`session_mcp`].
    pub session_mcp: SessionMcp,
    pub handoff_context: Option<String>,
    /// What Fondation's central memory gives this turn (`<fondation-memory>` block, #15), sent
    /// before everything else by every adapter. `None` when injection is off or nothing is new.
    pub memory_context: Option<String>,
    /// Effort / Thinking chosen in the composer for this turn.
    pub model_options: Option<TurnModelOptions>,
    /// Environment variables of the provider instance (Settings > Providers > Environment
    /// variables), secret references already read. Set on the agent's process only.
    pub env: Vec<(String, String)>,
    /// Conversation of the thread for a fresh session, built only when the native session named
    /// by `provider_session_id` turns out to be lost while the turn runs (the CLI refuses
    /// `--resume`): the retry then gets the conversation. `None` when there is no
    /// session to lose or the caller has no history to give.
    pub lost_session_replay: Option<ReplayContext>,
}

impl TurnRequest {
    /// Text sent to the agent: the handoff context (provider switch, rewind, fork or lost
    /// session replay) before the user's message, else the message alone. Every adapter sends
    /// this, so a thread that switches to any provider brings its conversation along.
    ///
    /// The central memory block, when there is one, comes first.
    pub fn prompt_text(&self) -> String {
        let body = match &self.handoff_context {
            Some(h) if !h.trim().is_empty() => format!("{h}\n\n{}", self.text),
            _ => self.text.clone(),
        };
        match &self.memory_context {
            Some(m) if !m.trim().is_empty() => format!("{m}\n\n{body}"),
            _ => body,
        }
    }
}

/// Lazily built replay text (see [`TurnRequest::lost_session_replay`]). Reading the thread's
/// history costs a store read, so it is done only when a lost session forces a fresh one.
#[derive(Clone)]
pub struct ReplayContext(Arc<dyn Fn() -> Option<String> + Send + Sync>);

impl ReplayContext {
    pub fn new(build: impl Fn() -> Option<String> + Send + Sync + 'static) -> Self {
        Self(Arc::new(build))
    }

    /// The replay text, or `None` when the thread has nothing to replay.
    pub fn build(&self) -> Option<String> {
        (self.0)()
    }
}

impl std::fmt::Debug for ReplayContext {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ReplayContext(..)")
    }
}

/// Room in a turn's event channel. A full channel makes the adapter wait (and the CLI block on
/// its stdout pipe) instead of growing the daemon's memory without bound.
pub const PROVIDER_EVENT_CAPACITY: usize = 1024;

/// The bounded channel a turn's events travel on (`ProviderAdapter::run_turn`).
pub fn event_channel() -> (
    tokio::sync::mpsc::Sender<ProviderEvent>,
    tokio::sync::mpsc::Receiver<ProviderEvent>,
) {
    tokio::sync::mpsc::channel(PROVIDER_EVENT_CAPACITY)
}

#[derive(Debug, Clone)]
pub enum ProviderEvent {
    SessionBound {
        thread_id: String,
        session_id: String,
    },
    TurnStarted {
        thread_id: String,
        run_id: String,
    },
    ItemUpserted(TurnItem),
    RequestOpened {
        thread_id: String,
        run_id: String,
        item: TurnItem,
    },
    CommandOutput {
        command_id: String,
        data: Vec<u8>,
    },
    TurnCompleted {
        thread_id: String,
        run_id: String,
    },
    UsageLimited {
        thread_id: String,
        run_id: String,
        reset_at_ms: i64,
    },
    TurnFailed {
        thread_id: String,
        run_id: String,
        code: String,
        message: String,
        /// Technical detail (exit code, stderr tail) behind `message`, for the row's "Details".
        detail: Option<String>,
    },
    /// Tokens and cost the provider reported for the turn (or one attempt of it): the daemon
    /// adds them to the turn's usage ledger row.
    TurnUsage {
        thread_id: String,
        run_id: String,
        usage: TurnUsage,
    },
    /// Pi `extension_ui_request` `setStatus` (provider-pi adapter.ts): a status line an
    /// extension keeps on the provider session; an empty text removes the key.
    ExtensionStatus {
        thread_id: String,
        key: String,
        text: String,
    },
    /// The agent is alive and working on the turn without visible output yet: an ACP
    /// `session/update` other than message text (title, usage, config, commands, retry notice).
    /// Counts as progress for the first-output watchdog; nothing is shown for it.
    AgentActivity {
        thread_id: String,
        run_id: String,
    },
}

#[async_trait]
pub trait ProviderAdapter: Send + Sync {
    fn instance_id(&self) -> &str;
    fn label(&self) -> &str;
    fn driver_kind(&self) -> &str;
    fn default_model(&self) -> Option<String>;
    fn models(&self) -> Vec<ModelDescriptor>;
    fn capabilities(&self) -> ProviderCapabilities;
    /// `Some("credentials")` or `Some("external")` while the provider cannot list models yet.
    fn auth_required(&self) -> Option<String> {
        None
    }
    /// `auth.subscriptionSharing` + `auth.email`: `Some(email)` (possibly `None` inside) while the
    /// provider is signed in with a ChatGPT account whose plan pays for eligible usage.
    fn subscription_sharing(&self) -> Option<Option<String>> {
        None
    }
    /// `true` for an internal engine (the native bot engine) that turns reach by id but that no
    /// provider list shows: `list_ids` and `list_statuses` skip it.
    fn hidden(&self) -> bool {
        false
    }
    /// Product behind the instance for its logo (`opencode`, `gemini`...), when the driver kind
    /// does not say it (every ACP agent is `acp`).
    fn brand(&self) -> Option<String> {
        None
    }
    /// Binary the instance runs: resolved path when found, else the name looked up.
    fn binary(&self) -> Option<String> {
        None
    }
    /// Where `models()` comes from (`ProviderInstanceStatus::model_source`), and the Unix time of
    /// the last live listing. None: a built-in catalog.
    fn model_source(&self) -> Option<(String, Option<u64>)> {
        None
    }
    /// Lists the provider's models again now, past any cache (Settings "Refresh models", app start).
    /// Providers whose list is read at each status call keep this default.
    async fn refresh_models(&self) {}
    async fn health_check(&self) -> (bool, Option<String>);
    async fn run_turn(
        &self,
        req: TurnRequest,
        events_tx: mpsc::Sender<ProviderEvent>,
    ) -> Result<(), ProviderError>;
    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError>;
    /// "Force stop": kills the turn's process at once (SIGKILL) when it ignores Stop.
    /// Adapters without a process fall back to `cancel_turn`.
    async fn force_stop(&self, thread_id: &str) -> Result<(), ProviderError> {
        self.cancel_turn(thread_id).await
    }
    /// Pid of the process running the thread's turn, if any.
    fn running_pid(&self, _thread_id: &str) -> Option<u32> {
        None
    }
    /// `Some(false)` when the native session `session_id` can no longer be resumed for a turn
    /// with environment `env` (its transcript is gone, or it was made under another account).
    /// The daemon then starts a fresh session and replays the conversation. `None`: unknown.
    fn session_resumable(&self, _session_id: &str, _env: &[(String, String)]) -> Option<bool> {
        None
    }
    /// Mark ([`notes_mark`]) of the session notes `session_id` got last, for an agent that gets
    /// them in its prompt (ACP). The daemon keeps it, and gives it back after a restart (#12, #15).
    fn session_notes_mark(&self, _session_id: &str) -> Option<String> {
        None
    }
    /// What the daemon kept of an earlier run; what this adapter already knows wins.
    fn restore_session_notes_mark(&self, _session_id: &str, _mark: String) {}
    /// Delivers `text` into the turn running for `thread_id`. `Ok` only when the live agent
    /// received it. Adapters that cannot steer return `Unavailable`; the daemon then queues the
    /// message as the next turn instead of marking it delivered.
    async fn steer_turn(
        &self,
        _thread_id: &str,
        _steer_id: &str,
        _text: &str,
    ) -> Result<(), ProviderError> {
        Err(ProviderError::Unavailable(
            "steer not supported by this provider".into(),
        ))
    }
    /// Compacts the native session of `thread_id` (the provider's own compaction: Claude
    /// `/compact`, Codex `thread/compact`). Only called while no turn runs on the thread.
    /// Adapters without native compaction return `Unavailable`.
    async fn compact_session(
        &self,
        _req: &CompactionRequest,
    ) -> Result<CompactionOutcome, ProviderError> {
        Err(ProviderError::Unavailable(
            "compaction not supported by this provider".into(),
        ))
    }
    async fn resolve_request(
        &self,
        _thread_id: &str,
        _request_id: &str,
        _approved: bool,
        _text: Option<String>,
    ) -> Result<(), ProviderError> {
        Ok(())
    }
    /// Answers a question form (`UserInputRequest` with `questions`) by question id. `text` is the
    /// same answers formatted for the agent; adapters without structured answers send it as a
    /// plain answer.
    async fn resolve_user_input(
        &self,
        thread_id: &str,
        request_id: &str,
        _answers: &std::collections::BTreeMap<String, fondation_protocol::UserInputAnswer>,
        text: Option<String>,
    ) -> Result<(), ProviderError> {
        self.resolve_request(thread_id, request_id, true, text)
            .await
    }
}

const EFFORT_LEVELS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

fn valid_effort(opts: Option<&TurnModelOptions>) -> Option<&str> {
    opts?
        .reasoning_effort
        .as_deref()
        .filter(|e| EFFORT_LEVELS.contains(e))
}

/// Line the replay agent appends to its reasoning card, so a test or a capture shows the
/// options the turn really carried.
pub fn replay_options_note(opts: Option<&TurnModelOptions>) -> String {
    let mut parts = Vec::new();
    if let Some(e) = valid_effort(opts) {
        parts.push(format!("Effort: {e}"));
    }
    if let Some(t) = opts.and_then(|o| o.thinking) {
        parts.push(format!("Thinking: {}", if t { "on" } else { "off" }));
    }
    if let Some(f) = opts.and_then(|o| o.fast_mode) {
        parts.push(format!("Speed: {}", if f { "fast" } else { "standard" }));
    }
    if let Some(a) = valid_agent(opts) {
        parts.push(format!("Agent: {a}"));
    }
    // [wave19] Generic select descriptors.
    for (id, value) in opts.map(|o| &o.selects).into_iter().flatten() {
        parts.push(format!("{id}: {value}"));
    }
    if parts.is_empty() {
        String::new()
    } else {
        format!(" {}.", parts.join(". "))
    }
}

/// OpenCode agent name from the turn options: a plain slug such as `build`.
fn valid_agent(opts: Option<&TurnModelOptions>) -> Option<&str> {
    opts?.agent.as_deref().filter(|a| {
        !a.is_empty()
            && a.len() <= 64
            && a.chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    })
}

/// Claude CLI flags for the turn options: `--effort <level>`, and one `--settings` JSON with the
/// Thinking switch (`alwaysThinkingEnabled`) and Fast mode (`fastMode`)
/// (`claudeLiveSelectionFlagSettings`), and the deny rules of the daemon's credential files
/// (`claude_permissions::protected_deny_rules`, SEC1).
pub fn claude_option_args(opts: Option<&TurnModelOptions>) -> Vec<String> {
    let mut args = Vec::new();
    if let Some(e) = valid_effort(opts) {
        args.push("--effort".to_string());
        args.push(e.to_string());
    }
    let mut settings = serde_json::Map::new();
    if let Some(t) = opts.and_then(|o| o.thinking) {
        settings.insert("alwaysThinkingEnabled".into(), json!(t));
    }
    if let Some(f) = opts.and_then(|o| o.fast_mode) {
        settings.insert("fastMode".into(), json!(f));
    }
    let deny = claude_permissions::protected_deny_rules();
    if !deny.is_empty() {
        settings.insert("permissions".into(), json!({ "deny": deny }));
    }
    if !settings.is_empty() {
        args.push("--settings".to_string());
        args.push(Value::Object(settings).to_string());
    }
    args
}

/// [`claude_option_args`] for a given model: the effort goes through the model's manifest profile
/// , so the CLI never gets a level the model
/// rejects. `None` model keeps the effort as chosen.
pub fn claude_option_args_for(model: Option<&str>, opts: Option<&TurnModelOptions>) -> Vec<String> {
    let mapped = valid_effort(opts).and_then(|e| model_catalog::claude_effort(model, e));
    let adjusted = opts.map(|o| TurnModelOptions {
        reasoning_effort: mapped.clone(),
        ..o.clone()
    });
    claude_option_args(adjusted.as_ref())
}

/// Request 2 of a Codex turn: `thread/resume` of the Codex thread named by
/// `provider_session_id` when `resume`, else `thread/start`. Same cwd, model, approval policy
/// and MCP config either way.
pub fn codex_thread_open(req: &TurnRequest, model: &str, resume: bool) -> Value {
    let mut params = json!({
        "cwd": req.cwd.display().to_string(),
        "model": model,
        "approvalPolicy": match req.runtime_mode {
            RuntimeMode::FullAccess => "never",
            RuntimeMode::Auto | RuntimeMode::AutoAcceptEdits => "on-request",
            RuntimeMode::Supervised => "untrusted",
        }
    });
    if let Some(cfg) = session_mcp::codex_config(&req.session_mcp, req.runtime_mode) {
        params["config"] = cfg;
    }
    let method = match (resume, req.provider_session_id.as_deref()) {
        (true, Some(sid)) => {
            params["threadId"] = json!(sid);
            // The turns stay in Codex; only the live thread is needed here.
            params["excludeTurns"] = json!(true);
            "thread/resume"
        }
        _ => "thread/start",
    };
    json!({ "jsonrpc": "2.0", "id": 2, "method": method, "params": params })
}

/// `turn/start.sandboxPolicy` of a Codex turn, from the answer to [`codex_thread_open`].
///
/// In a folder Codex does not know it starts read-only, and a command runs in that sandbox also
/// when the person allowed it: it ended with exit code 0 and had written nothing. In Supervised
/// every command and edit asks first, so an allowed one may write in the project (not outside it,
/// and with no network). Any other sandbox comes from the person's Codex settings and stays.
pub fn codex_turn_sandbox(mode: RuntimeMode, opened: &Value) -> Option<Value> {
    let read_only = opened
        .pointer("/result/sandbox/type")
        .and_then(Value::as_str)
        == Some("readOnly");
    (mode == RuntimeMode::Supervised && read_only).then(|| json!({ "type": "workspaceWrite" }))
}

/// Why a Codex turn failed, read from one app-server message (see [`codex_turn_failure`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexFailure {
    pub code: String,
    pub message: String,
    pub detail: Option<String>,
}

/// A Codex app-server message that ends the turn in failure: a `turn/completed` whose turn
/// `failed`, a final `error` notification (`willRetry: false`), or an error answer to
/// `thread/start` / `turn/start`. A signed-out Codex (HTTP 401, `unauthorized`) says how to sign
/// in. Before this, such a turn ended "completed" with an empty answer.
pub fn codex_turn_failure(v: &Value) -> Option<CodexFailure> {
    let err = match v.get("method").and_then(Value::as_str) {
        Some("turn/completed") => {
            let turn = v.pointer("/params/turn")?;
            let failed = turn.get("status").and_then(Value::as_str) == Some("failed");
            let err = turn.get("error").filter(|e| !e.is_null());
            match (failed, err) {
                (true, Some(e)) => e.clone(),
                (true, None) => json!({ "message": "Codex reported the turn as failed." }),
                _ => return None,
            }
        }
        Some("error") => {
            if v.pointer("/params/willRetry").and_then(Value::as_bool) == Some(true) {
                return None;
            }
            v.pointer("/params/error")?.clone()
        }
        Some(_) => return None,
        None => {
            let id = v.get("id").and_then(Value::as_i64)?;
            if !(id == 2 || id == 3) {
                return None;
            }
            v.get("error")?.clone()
        }
    };
    let raw = err
        .get("message")
        .and_then(Value::as_str)
        .unwrap_or("Codex failed without a message.")
        .trim()
        .to_string();
    let info = err.get("codexErrorInfo");
    let info_is = |k: &str| info.and_then(Value::as_str) == Some(k);
    let http_status = info
        .and_then(|i| i.pointer("/httpConnectionFailed/httpStatusCode"))
        .and_then(Value::as_u64);
    let unauthorized = info_is("unauthorized")
        || http_status == Some(401)
        || raw.contains("401 Unauthorized")
        || raw.to_ascii_lowercase().contains("not logged in");
    let detail = err
        .get("additionalDetails")
        .and_then(Value::as_str)
        .map(|d| format!("{raw}\n{d}"))
        .or_else(|| Some(raw.clone()));
    if unauthorized {
        return Some(CodexFailure {
            code: "provider_auth".into(),
            message: "Codex is not signed in. Run `codex login` in a terminal, then send the message again.".into(),
            detail,
        });
    }
    let code = if info_is("usageLimitExceeded") {
        "usage_limit"
    } else if info_is("modelNotFound") {
        "model_not_found"
    } else if info_is("contextWindowExceeded") {
        "context_window_exceeded"
    } else {
        "provider_error"
    };
    Some(CodexFailure {
        code: code.into(),
        message: format!("Codex: {raw}"),
        detail,
    })
}

/// How one `codex app-server` process ended its turn.
struct CodexRunEnd {
    failure: Option<CodexFailure>,
    /// Items reached the timeline before the end.
    output: bool,
}

/// The server refused the turn's model: `modelNotFound`, or a message such as "The
/// 'gpt-6.1-sol' model is not supported when using Codex with a ChatGPT account".
pub fn codex_model_rejected(f: &CodexFailure) -> bool {
    if f.code == "model_not_found" {
        return true;
    }
    if f.code != "provider_error" {
        return false;
    }
    let m = f.message.to_ascii_lowercase();
    m.contains("model")
        && [
            "not supported",
            "does not exist",
            "not found",
            "unknown model",
            "invalid model",
            "not available",
        ]
        .iter()
        .any(|k| m.contains(k))
}

/// Notice above a turn that ran on `fallback` because the server refused `rejected`.
pub fn codex_model_fallback_notice(rejected: &str, fallback: &str) -> String {
    format!(
        "Codex refused the model {rejected}, so this turn used {fallback} instead. Pick another model in the model menu to stop seeing this."
    )
}

/// A Codex process that stopped before ending its turn: its exit code and last stderr lines.
pub fn codex_exit_failure(exit_code: Option<i32>, stderr_tail: &str) -> CodexFailure {
    let tail = stderr_tail.trim();
    let message = match exit_code {
        Some(c) => format!("Codex stopped before finishing the turn (exit code {c})."),
        None => "Codex stopped before finishing the turn.".to_string(),
    };
    let detail = (!tail.is_empty()).then(|| tail.to_string());
    CodexFailure {
        code: "provider_exited".into(),
        message: match tail.lines().last() {
            Some(last) if !last.trim().is_empty() => format!("{message} {}", last.trim()),
            _ => message,
        },
        detail,
    }
}

/// Codex `turn/start` effort for a model whose catalog lists `supported` levels: the chosen level
/// when the model has it (GPT-6 models accept `max`), else the next lower one. Unknown list: the
/// historical mapping of [`codex_effort`].
pub fn codex_effort_for(opts: Option<&TurnModelOptions>, supported: &[String]) -> Option<String> {
    let e = valid_effort(opts)?;
    if supported.is_empty() {
        return codex_effort(opts).map(String::from);
    }
    model_catalog::clamp_effort(e, supported)
}

/// `getCodexServiceTierOptionValue`: Fast mode sends `serviceTier: "fast"`; Standard sends
/// nothing (Codex keeps its default tier).
pub fn codex_service_tier(opts: Option<&TurnModelOptions>) -> Option<&'static str> {
    (opts?.fast_mode == Some(true)).then_some("fast")
}

/// ACP `session/set_mode` request that selects the OpenCode agent (`agent` option, ACP mode
/// `build` / `plan`), or None when the turn names no agent.
pub fn acp_set_mode_request(
    session_id: &str,
    opts: Option<&TurnModelOptions>,
    id: u64,
) -> Option<Value> {
    let agent = valid_agent(opts)?;
    Some(json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "session/set_mode",
        "params": { "sessionId": session_id, "modeId": agent }
    }))
}

/// Codex app-server `turn/start` effort (its scale stops at `xhigh`, so `max` maps there).
pub fn codex_effort(opts: Option<&TurnModelOptions>) -> Option<&'static str> {
    match valid_effort(opts)? {
        "low" => Some("low"),
        "medium" => Some("medium"),
        "high" => Some("high"),
        _ => Some("xhigh"),
    }
}

mod replay;
pub use replay::*;
mod claude;
pub mod claude_models;
pub use claude::*;
mod codex;
pub use codex::*;
mod acp;
pub use acp::*;
mod registry;
pub use registry::*;

/// Codex `auth.json`: a ChatGPT login (`auth_mode: "chatgpt"`, or tokens without an API key) means
/// usage draws on the ChatGPT plan. The email comes from the id token claims.
pub fn codex_chatgpt_sharing(auth_json: &str) -> Option<Option<String>> {
    let v: serde_json::Value = serde_json::from_str(auth_json).ok()?;
    let mode = v.get("auth_mode").and_then(|m| m.as_str());
    let has_key = v
        .get("OPENAI_API_KEY")
        .and_then(|k| k.as_str())
        .is_some_and(|k| !k.is_empty());
    let tokens = v.get("tokens").filter(|t| t.is_object());
    let chatgpt = match mode {
        Some(m) => m.eq_ignore_ascii_case("chatgpt"),
        None => tokens.is_some() && !has_key,
    };
    if !chatgpt {
        return None;
    }
    let email = tokens
        .and_then(|t| t.get("id_token"))
        .and_then(|t| t.as_str())
        .and_then(|jwt| jwt.split('.').nth(1))
        .and_then(base64url_decode)
        .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
        .and_then(|c| c.get("email").and_then(|e| e.as_str()).map(str::to_string));
    Some(email)
}

fn base64url_decode(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len() * 3 / 4);
    let (mut acc, mut bits) = (0u32, 0u32);
    for c in s.bytes().filter(|c| *c != b'=') {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'-' | b'+' => 62,
            b'_' | b'/' => 63,
            _ => return None,
        } as u32;
        acc = (acc << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Some(out)
}

#[cfg(test)]
mod chatgpt_sharing_tests {
    use super::*;

    #[test]
    fn chatgpt_login_shares_the_plan_and_api_key_does_not() {
        // id token payload {"email":"dev@example.test"}
        let jwt = "x.eyJlbWFpbCI6ImRldkBleGFtcGxlLnRlc3QifQ.y";
        let chatgpt = format!(
            r#"{{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{{"id_token":"{jwt}"}}}}"#
        );
        assert_eq!(
            codex_chatgpt_sharing(&chatgpt),
            Some(Some("dev@example.test".into()))
        );
        assert_eq!(
            codex_chatgpt_sharing(r#"{"auth_mode":"apikey","OPENAI_API_KEY":"k"}"#),
            None
        );
        assert_eq!(codex_chatgpt_sharing(r#"{"OPENAI_API_KEY":"k"}"#), None);
        assert_eq!(
            codex_chatgpt_sharing(r#"{"OPENAI_API_KEY":null,"tokens":{}}"#),
            Some(None)
        );
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

#[cfg(test)]
mod replay_alt_tests {
    use super::*;
    use fondation_protocol::ProviderInstanceConfig;

    #[test]
    fn replay_alt_has_its_own_label_driver_and_model() {
        let a = ReplayAdapter::new_alt("replay-alt");
        assert_eq!(a.label(), "Test Agent B");
        assert_eq!(a.driver_kind(), "replay-alt");
        assert_eq!(a.default_model().as_deref(), Some("replay-alt-v1"));
        let r = ReplayAdapter::new("replay");
        assert_ne!(r.driver_kind(), a.driver_kind());
        let reg = ProviderRegistry::default();
        reg.register_from_config(&ProviderInstanceConfig {
            instance_id: "b".into(),
            label: String::new(),
            driver_kind: "replay-alt".into(),
            binary_path: None,
            args: vec![],
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        });
        assert_eq!(reg.get("b").unwrap().label(), "Test Agent B");
    }
}

#[cfg(test)]
mod acp_auth_tests {
    use super::*;
    use fondation_protocol::ProviderInstanceConfig;

    #[test]
    fn native_driver_without_binary_runs_its_cli_over_acp_and_merges() {
        let reg = ProviderRegistry::default();
        let cfg = |id: &str, kind: &str, bin: Option<&str>, args: &[&str]| ProviderInstanceConfig {
            instance_id: id.into(),
            label: "OpenCode".into(),
            driver_kind: kind.into(),
            binary_path: bin.map(String::from),
            args: args.iter().map(|a| a.to_string()).collect(),
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        };
        // Native OpenCode instance: no binary, driver `opencode`. It used to run `acp`.
        reg.register_from_config(&cfg("opencode", "opencode", None, &[]));
        let a = reg.get("opencode").unwrap();
        assert_eq!(a.brand().as_deref(), Some("opencode"));
        assert!(
            a.binary().unwrap().ends_with("opencode"),
            "{:?}",
            a.binary()
        );
        assert!(
            reg.list_ids().contains(&"opencode".to_string()),
            "alone it is listed"
        );
        // With the registry ACP instance of the same product, the list shows one OpenCode.
        reg.register_from_config(&cfg("opencode-acp", "acp", Some("opencode"), &["acp"]));
        let ids = reg.list_ids();
        assert!(ids.contains(&"opencode-acp".to_string()), "{ids:?}");
        assert!(!ids.contains(&"opencode".to_string()), "merged: {ids:?}");
        assert!(reg.get("opencode").is_some(), "its old threads still route");
    }

    #[test]
    fn resolve_binary_finds_executables_only() {
        let dir = std::env::temp_dir().join(format!("fondation-resolve-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let exe_path = dir.join("agent-bin");
        let plain = dir.join("not-exec");
        std::fs::write(&exe_path, "#!/bin/sh\n").unwrap();
        std::fs::write(&plain, "x").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&exe_path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        assert_eq!(
            resolve_binary(&exe_path.display().to_string()),
            Some(exe_path.clone())
        );
        assert_eq!(resolve_binary(&plain.display().to_string()), None);
        assert_eq!(resolve_binary("fondation-no-such-binary-7f3a"), None);
        assert_eq!(resolve_binary("  "), None);
        // `sh` is on every PATH: found by name.
        assert!(resolve_binary("sh").is_some());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn acp_credential_and_setup_args_gate_models() {
        let var = "FONDATION_TEST_ACP_KEY_UNSET_7F3A";
        let a = AcpStdioAdapter::new(
            "g",
            "Gemini",
            "gemini",
            vec![format!("FONDATION_CREDENTIAL_ENV={var}"), "--acp".into()],
        );
        assert_eq!(a.args, vec!["--acp".to_string()]);
        assert_eq!(a.auth_required().as_deref(), Some("credentials"));
        assert!(a.models().is_empty());
        let dir = std::env::temp_dir().join(format!("fondation-acp-auth-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("creds.json");
        let _ = std::fs::remove_file(&file);
        let b = AcpStdioAdapter::new(
            "o",
            "Other",
            "other",
            vec![format!("FONDATION_SETUP_FILE={}", file.display())],
        );
        assert_eq!(b.auth_required().as_deref(), Some("external"));
        assert!(b.models().is_empty());
        std::fs::write(&file, "{}").unwrap();
        assert_eq!(b.auth_required(), None);
        assert_eq!(b.models().len(), 1);
        let c = AcpStdioAdapter::new("p", "Plain", "plain", vec![]);
        assert_eq!(c.auth_required(), None);
        assert_eq!(c.models().len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod claude_config_dir_tests {
    use super::*;

    #[test]
    fn reads_and_expands_config_dir() {
        assert_eq!(
            claude_config_dir_from_args(&["CLAUDE_CONFIG_DIR=/tmp/work".into()]),
            Some(PathBuf::from("/tmp/work"))
        );
        assert_eq!(claude_config_dir_from_args(&["--x".into()]), None);
        assert_eq!(
            claude_config_dir_from_args(&["CLAUDE_CONFIG_DIR=".into()]),
            None
        );
        let home = std::env::var("HOME").unwrap();
        assert_eq!(
            claude_config_dir_from_args(&["CLAUDE_CONFIG_DIR=~/.claude-work".into()]),
            Some(PathBuf::from(home).join(".claude-work"))
        );
    }
}

#[cfg(test)]
mod replay_json_failure_tests {
    use super::*;

    #[test]
    fn json_failure_is_an_api_error_envelope_with_a_nested_message() {
        let body = replay_json_failure();
        let v: serde_json::Value = serde_json::from_str(&body).expect("valid JSON");
        assert_eq!(
            v["error"]["message"].as_str(),
            Some("Replay agent: the provider is overloaded. Try again in a moment.")
        );
        // Long enough that the thread banner folds it behind "Show full error".
        assert!(body.len() > 180);
    }
}

#[cfg(test)]
mod hidden_adapter_tests {
    use super::*;

    /// A replay adapter that the registry must keep out of every list.
    struct Hidden(ReplayAdapter);

    #[async_trait]
    impl ProviderAdapter for Hidden {
        fn instance_id(&self) -> &str {
            self.0.instance_id()
        }
        fn label(&self) -> &str {
            self.0.label()
        }
        fn driver_kind(&self) -> &str {
            self.0.driver_kind()
        }
        fn default_model(&self) -> Option<String> {
            self.0.default_model()
        }
        fn models(&self) -> Vec<ModelDescriptor> {
            self.0.models()
        }
        fn capabilities(&self) -> ProviderCapabilities {
            self.0.capabilities()
        }
        fn hidden(&self) -> bool {
            true
        }
        async fn health_check(&self) -> (bool, Option<String>) {
            (true, None)
        }
        async fn run_turn(
            &self,
            req: TurnRequest,
            events_tx: mpsc::Sender<ProviderEvent>,
        ) -> Result<(), ProviderError> {
            self.0.run_turn(req, events_tx).await
        }
        async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError> {
            self.0.cancel_turn(thread_id).await
        }
    }

    #[tokio::test]
    async fn hidden_adapters_are_not_listed() {
        let reg = ProviderRegistry::default();
        reg.register(Arc::new(ReplayAdapter::new("shown")));
        reg.register(Arc::new(Hidden(ReplayAdapter::new("secret-engine"))));
        assert!(!ReplayAdapter::new("x").hidden());
        assert_eq!(reg.list_ids(), vec!["shown".to_string()]);
        let ids: Vec<String> = reg
            .list_statuses()
            .await
            .into_iter()
            .map(|s| s.instance_id)
            .collect();
        assert_eq!(ids, vec!["shown".to_string()]);
        // Turns still reach it by id.
        assert!(reg.get("secret-engine").is_some_and(|a| a.hidden()));
    }
}
