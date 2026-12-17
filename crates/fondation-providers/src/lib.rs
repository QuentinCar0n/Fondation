pub mod acp_models;
pub mod acp_permissions;
pub mod claude_hooks;
pub mod claude_permissions;
pub mod claude_questions;
pub mod claude_session;
pub mod claude_tools;
pub mod codex_approvals;
pub mod codex_items;
pub mod custom_models;
pub mod line_reader;
pub mod model_catalog;
pub mod review_guide_replay;
pub mod session_mcp;
pub mod turn_usage;

pub use session_mcp::{SessionMcp, SessionMcpServer, SessionMcpStdio};
pub use turn_usage::TurnUsage;

/// 96x54 PNG (four colour bands) used by the replay agent's `/image` answer.
const REPLAY_CHART_PNG_B64: &str = "iVBORw0KGgoAAAANSUhEUgAAAGAAAAA2CAYAAAA4T5zSAAAAiklEQVR42u3RMQ0AIAwAsElADJJIOFCBLGShYBjg3dejChp93ayUJ0q1s0vlmKVCgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIEPD3ALJCYI2ax7N6AAAAAElFTkSuQmCC";

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_protocol::{
    InteractionMode, ModelDescriptor, ProviderAppearance, ProviderCapabilities,
    ProviderInstanceConfig, ProviderInstanceStatus, RuntimeMode, TodoEntry, TurnItem, TurnItemKind,
    TurnModelOptions,
};
use parking_lot::{Mutex, RwLock};
use serde_json::{Value, json};
use thiserror::Error;
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{mpsc, oneshot};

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
    /// Effort / Thinking chosen in the composer for this turn (T3 `modelSelection.options`).
    pub model_options: Option<TurnModelOptions>,
    /// Environment variables of the provider instance (Settings > Providers > Environment
    /// variables), secret references already read. Set on the agent's process only.
    pub env: Vec<(String, String)>,
    /// Conversation of the thread for a fresh session, built only when the native session named
    /// by `provider_session_id` turns out to be lost while the turn runs (the CLI refuses
    /// `--resume`): the retry then gets the conversation, like T3 Code. `None` when there is no
    /// session to lose or the caller has no history to give.
    pub lost_session_replay: Option<ReplayContext>,
}

impl TurnRequest {
    /// Text sent to the agent: the handoff context (provider switch, rewind, fork or lost
    /// session replay) before the user's message, else the message alone. Every adapter sends
    /// this, so a thread that switches to any provider brings its conversation along.
    pub fn prompt_text(&self) -> String {
        match &self.handoff_context {
            Some(h) if !h.trim().is_empty() => format!("{h}\n\n{}", self.text),
            _ => self.text.clone(),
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
    /// T3 Pi `extension_ui_request` `setStatus` (provider-pi adapter.ts): a status line an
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
    /// T3 `auth.subscriptionSharing` + `auth.email`: `Some(email)` (possibly `None` inside) while the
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
        events_tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError>;
    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError>;
    /// T3 "Force stop": kills the turn's process at once (SIGKILL) when it ignores Stop.
    /// Adapters without a process fall back to `cancel_turn`.
    async fn force_stop(&self, thread_id: &str) -> Result<(), ProviderError> {
        self.cancel_turn(thread_id).await
    }
    /// Pid of the process running the thread's turn, if any (T3 host pressure "heaviest agents").
    fn running_pid(&self, _thread_id: &str) -> Option<u32> {
        None
    }
    /// `Some(false)` when the native session `session_id` can no longer be resumed for a turn
    /// with environment `env` (its transcript is gone, or it was made under another account).
    /// The daemon then starts a fresh session and replays the conversation. `None`: unknown.
    fn session_resumable(&self, _session_id: &str, _env: &[(String, String)]) -> Option<bool> {
        None
    }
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
    // [wave19] Generic select descriptors (T3 ThreadSettingsSheet "Options").
    for (id, value) in opts.map(|o| &o.selects).into_iter().flatten() {
        parts.push(format!("{id}: {value}"));
    }
    if parts.is_empty() {
        String::new()
    } else {
        format!(" {}.", parts.join(". "))
    }
}

/// OpenCode agent name from the turn options (T3 `agent`): a plain slug such as `build`.
fn valid_agent(opts: Option<&TurnModelOptions>) -> Option<&str> {
    opts?.agent.as_deref().filter(|a| {
        !a.is_empty()
            && a.len() <= 64
            && a.chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    })
}

/// Claude CLI flags for the turn options: `--effort <level>`, and one `--settings` JSON with the
/// Thinking switch (`alwaysThinkingEnabled`) and Fast mode (`fastMode`), like T3's
/// `claudeLiveSelectionFlagSettings`.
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
    if !settings.is_empty() {
        args.push("--settings".to_string());
        args.push(Value::Object(settings).to_string());
    }
    args
}

/// [`claude_option_args`] for a given model: the effort goes through the model's manifest profile
/// (T3 `effortMap`, then only the levels the profile offers), so the CLI never gets a level the model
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
    if let Some(cfg) = session_mcp::codex_config(&req.session_mcp) {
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

/// T3 `getCodexServiceTierOptionValue`: Fast mode sends `serviceTier: "fast"`; Standard sends
/// nothing (Codex keeps its default tier).
pub fn codex_service_tier(opts: Option<&TurnModelOptions>) -> Option<&'static str> {
    (opts?.fast_mode == Some(true)).then_some("fast")
}

/// T3 Claude catalog: the `fastMode` descriptor exists on the Opus models and on Fable 5.2,
/// not on Sonnet or Haiku.
pub fn claude_model_supports_fast_mode(model_id: &str) -> bool {
    let m = model_id.to_ascii_lowercase();
    m.contains("opus") || m.contains("fable-5-2")
}

/// ACP `session/set_mode` request that selects the OpenCode agent (T3 `agent` option, ACP mode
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

// ── 1. Deterministic Replay Adapter (CI, Benchmarks & Interactive Full-Card Testing) ──

/// Demande de démonstration à deux questions : un choix multiple d'au moins deux options et un
/// choix simple avec descriptions, refusable (T3 `multiSelect`, `minSelections`, `dismissible`).
/// Body of the replay agent's `/fail json` failure: a provider API error envelope.
pub fn replay_json_failure() -> String {
    serde_json::json!({
        "type": "error",
        "error": {
            "type": "overloaded_error",
            "message": "Replay agent: the provider is overloaded. Try again in a moment.",
            "details": {
                "request_id": "req_replay_0001",
                "retry_after_seconds": 30,
                "region": "replay-local",
                "hint": "This is the full error body the provider returned, kept for diagnosis."
            }
        }
    })
    .to_string()
}

pub fn replay_question_form(request_id: String) -> TurnItemKind {
    use fondation_protocol::{UserInputOption, UserInputQuestion};
    let opt = |label: &str, description: Option<&str>| UserInputOption {
        label: label.into(),
        description: description.map(Into::into),
        ..Default::default()
    };
    TurnItemKind::UserInputRequest {
        request_id,
        prompt: "Préparer la version".into(),
        options: vec![],
        answer: None,
        answer_attachments: vec![],
        multi_select: false,
        questions: vec![
            UserInputQuestion {
                id: "platforms".into(),
                header: "Plateformes".into(),
                question: "Quelles plateformes livrer dans cette version ?".into(),
                options: vec![opt("iOS", None), opt("macOS", None), opt("Web", None)],
                multi_select: true,
                min_selections: Some(2),
                required: Some(true),
                ..Default::default()
            },
            UserInputQuestion {
                id: "channel".into(),
                header: "Canal".into(),
                question: "Par quel canal publier ?".into(),
                options: vec![
                    opt(
                        "TestFlight (Recommandé)",
                        Some("Testeurs internes, sans revue."),
                    ),
                    opt("App Store", Some("Revue Apple, publication publique.")),
                ],
                allow_custom_answer: Some(false),
                ..Default::default()
            },
        ],
        answers: Default::default(),
        dismissible: true,
    }
}

/// Visible text of the turn Fondation sends to resume a turn a daemon restart interrupted
/// (fondation-remote restart_resume.rs). The replay agent recognizes it.
pub const RESUME_AFTER_RESTART_TEXT: &str =
    "Continue where you left off. Fondation restarted while you were working.";

/// `/longturn N` (seconds, default 20, at most 600) of a replay prompt.
fn replay_long_turn_secs(lower: &str) -> Option<u64> {
    let rest = lower.split("/longturn").nth(1)?;
    let n = rest
        .split_whitespace()
        .next()
        .and_then(|w| w.parse::<u64>().ok())
        .unwrap_or(20);
    Some(n.clamp(1, 600))
}

pub struct ReplayAdapter {
    id: String,
    /// Second scripted agent for handoff tests (`replay-alt`, "Test Agent B"): another label, driver
    /// and model, so a thread can really change provider without a paid agent.
    alt: bool,
    #[allow(clippy::type_complexity)]
    pending_resolvers: Mutex<HashMap<String, oneshot::Sender<(bool, Option<String>)>>>,
}

impl ReplayAdapter {
    pub fn new(id: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            alt: false,
            pending_resolvers: Mutex::new(HashMap::new()),
        }
    }

    /// The "Test Agent B" variant: driver `replay-alt`, model `replay-alt-v1`. Test configuration only.
    pub fn new_alt(id: impl Into<String>) -> Self {
        Self {
            alt: true,
            ..Self::new(id)
        }
    }
}

/// [wave19] The replay agent's generic `select` descriptors; it records the chosen values.
fn replay_select_options() -> Vec<fondation_protocol::ModelSelectDescriptor> {
    use fondation_protocol::{ModelSelectChoice, ModelSelectDescriptor};
    let choice = |id: &str, label: &str| ModelSelectChoice {
        id: id.into(),
        label: label.into(),
    };
    vec![
        ModelSelectDescriptor {
            id: "verbosity".into(),
            label: Some("Verbosity".into()),
            choices: vec![
                choice("low", "Low"),
                choice("medium", "Medium"),
                choice("high", "High"),
            ],
            default: Some("medium".into()),
        },
        ModelSelectDescriptor {
            id: "replay_tone".into(),
            label: None,
            choices: vec![choice("plain", "Plain"), choice("friendly", "Friendly")],
            default: None,
        },
    ]
}

#[async_trait]
impl ProviderAdapter for ReplayAdapter {
    /// Test stand-in: `FONDATION_TEST_CHATGPT_SHARING=1` (or `=<account>`) reports a ChatGPT-plan login.
    fn subscription_sharing(&self) -> Option<Option<String>> {
        let v = std::env::var("FONDATION_TEST_CHATGPT_SHARING")
            .ok()
            .filter(|v| !v.is_empty() && v != "0")?;
        Some(if v == "1" { None } else { Some(v) })
    }
    fn instance_id(&self) -> &str {
        &self.id
    }
    fn label(&self) -> &str {
        if self.alt {
            "Test Agent B"
        } else {
            "Replay (Deterministic)"
        }
    }
    fn driver_kind(&self) -> &str {
        if self.alt { "replay-alt" } else { "replay" }
    }
    fn default_model(&self) -> Option<String> {
        Some(
            if self.alt {
                "replay-alt-v1"
            } else {
                "replay-v1"
            }
            .into(),
        )
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        vec![ModelDescriptor {
            id: if self.alt {
                "replay-alt-v1"
            } else {
                "replay-v1"
            }
            .into(),
            label: if self.alt {
                "Test Agent B v1"
            } else {
                "Replay v1 (Local)"
            }
            .into(),
            context_window: 200_000,
            supports_reasoning: true,
            // The replay agent accepts every option and records it in its reasoning card.
            supports_fast_mode: true,
            agents: vec!["build".into(), "plan".into()],
            // [wave19] Generic `select` descriptors (T3 ThreadSettingsSheet "Options"): one with a label,
            // one without (the choice screen is then titled "Option", T3's fallback).
            options: replay_select_options(),
            ..Default::default()
        }]
    }
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_resume_session: true,
            can_fork_natively: true,
            can_steer_mid_turn: true,
            can_stream_reasoning: true,
            can_inject_mcp: true,
            supported_runtime_modes: vec![
                RuntimeMode::Supervised,
                RuntimeMode::AutoAcceptEdits,
                RuntimeMode::Auto,
                RuntimeMode::FullAccess,
            ],
            has_native_plan_mode: true,
            supports_subagents: true,
            supports_background_compaction: true,
            can_rollback_conversation: true,
            reports_usage_limits: true,
            provider_enforced_policy: true,
        }
    }
    async fn health_check(&self) -> (bool, Option<String>) {
        (true, Some("1.0.0-builtin".into()))
    }
    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let now = now_ms();
        let _ = tx.send(ProviderEvent::TurnStarted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        });

        let lower = req.text.trim().to_lowercase();

        // `/longturn N`: a turn with a native session that works N seconds, one streamed line per
        // half second. Restart tests stop the daemon in the middle of it.
        if let Some(secs) = replay_long_turn_secs(&lower) {
            let session_id = format!("replay_sess_{}", req.thread_id);
            let _ = tx.send(ProviderEvent::SessionBound {
                thread_id: req.thread_id.clone(),
                session_id,
            });
            let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
            let mut text = String::new();
            for step in 1..=secs * 2 {
                tokio::time::sleep(std::time::Duration::from_millis(500)).await;
                text.push_str(&format!("Step {step} done.\n"));
                let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                    id: msg_id.clone(),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now,
                    updated_at_ms: now_ms(),
                    kind: TurnItemKind::AssistantMessage {
                        text: text.clone(),
                        streaming: step < secs * 2,
                    },
                }));
            }
            let _ = tx.send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            });
            return Ok(());
        }
        // The turn Fondation sends after a restart: says which session it resumed and whether
        // the "do not redo" instruction came with it.
        if req.text == RESUME_AFTER_RESTART_TEXT {
            let instructed = req
                .handoff_context
                .as_deref()
                .is_some_and(|h| h.contains("before repeating a command"));
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::AssistantMessage {
                    text: format!(
                        "Resumed session {} after the restart{}.",
                        req.provider_session_id.as_deref().unwrap_or("(new)"),
                        if instructed {
                            ", with the restart instructions"
                        } else {
                            ""
                        }
                    ),
                    streaming: false,
                },
            }));
            let _ = tx.send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            });
            return Ok(());
        }

        // T3 review guide prompt: answer with a deterministic tour built from the checkout's diff.
        if review_guide_replay::is_review_guide_prompt(&req.text) {
            let (cwd, prompt) = (req.cwd.clone(), req.text.clone());
            let slow = review_guide_replay::prompt_preferences(&prompt)
                .is_some_and(|p| p.contains("/slow"));
            tokio::time::sleep(std::time::Duration::from_millis(if slow {
                20_000
            } else {
                1_500
            }))
            .await;
            let answer = tokio::task::spawn_blocking(move || {
                review_guide_replay::replay_review_guide(&cwd, &prompt)
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            match answer {
                Ok(text) => {
                    let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now_ms(),
                        updated_at_ms: now_ms(),
                        kind: TurnItemKind::AssistantMessage {
                            text,
                            streaming: false,
                        },
                    }));
                    let _ = tx.send(ProviderEvent::TurnCompleted {
                        thread_id: req.thread_id,
                        run_id: req.run_id,
                    });
                }
                Err(message) => {
                    let _ = tx.send(ProviderEvent::TurnFailed {
                        thread_id: req.thread_id,
                        run_id: req.run_id,
                        code: "replay_failure".into(),
                        message,
                        detail: None,
                    });
                }
            }
            return Ok(());
        }

        // Reasoning card
        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now,
            updated_at_ms: now,
            kind: TurnItemKind::Reasoning {
                text: format!(
                    "Analyzing request on `{}` in {:?} / {:?} mode.{}",
                    req.cwd.display(),
                    req.runtime_mode,
                    req.interaction_mode,
                    replay_options_note(req.model_options.as_ref())
                ),
                duration_ms: Some(18),
                collapsed: true,
            },
        }));

        // `/verifyaccount`: the provider asks the user to verify their account (T3 "Verify Google account").
        if lower.contains("/verifyaccount") {
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: "provider_verification".into(),
                message: "This account needs verification before it can continue: https://accounts.google.com/signin/continue".into(),
                detail: None,
            });
            return Ok(());
        }
        // `/fail`: the turn fails with a provider error (row "Failed" + error line in the thread list).
        if lower.contains("/fail") {
            // `/fail json`: the raw JSON body a provider API returns; the thread banner shows its nested
            // message and "Show full error" (T3 ThreadErrorBanner / ExpandableText).
            let message = if lower.contains("/fail json") {
                replay_json_failure()
            } else {
                "Replay agent: simulated provider failure (rate limited)".into()
            };
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: "replay_failure".into(),
                message,
                detail: Some(
                    "Exit code: 1\nstderr (last lines):\nAPI Error: 429 rate_limit_error (simulated by the replay agent)"
                        .into(),
                ),
            });
            return Ok(());
        }
        // [threads-B] `/usagelimit chatgpt` / `/usagelimit workspace`: the ChatGPT plan sharing limits T3
        // reports as provider failures (UsageLimitRecoveryCard "ChatGPT usage limit reached").
        if lower.contains("/usagelimit chatgpt") || lower.contains("/usagelimit workspace") {
            let workspace = lower.contains("/usagelimit workspace");
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: if workspace {
                    "subscription_sharing_workplace_individual_usage_limit_exceeded".into()
                } else {
                    "subscription_sharing_usage_limit_exceeded".into()
                },
                message: "Usage limit reached for your ChatGPT plan in other apps.".into(),
                detail: None,
            });
            return Ok(());
        }
        // `/usagelimit`: the turn works 6 s (time to queue follow-ups), then hits a usage limit that resets
        // in 5 minutes (T3 "Usage limit reached"; the queue stays paused).
        if lower.contains("/usagelimit") {
            let keep = tx.clone();
            let (thread_id, run_id) = (req.thread_id.clone(), req.run_id.clone());
            tokio::spawn(async move {
                tokio::time::sleep(std::time::Duration::from_secs(6)).await;
                let reset_at_ms = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0)
                    + 300_000;
                let _ = keep.send(ProviderEvent::UsageLimited {
                    thread_id,
                    run_id,
                    reset_at_ms,
                });
            });
            return Ok(());
        }
        // [threads-B] `/subagent native`: a provider-managed subagent card (no child thread in Fondation),
        // T3 thread-subagent-group "Provider-managed agent".
        if lower.contains("/subagent native") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::Subagent {
                    subagent_id: format!("sub_{}", uuid::Uuid::now_v7().simple()),
                    role: "Explore".into(),
                    child_thread_id: None,
                    status: "completed".into(),
                },
            }));
        }
        // [threads-A] `/pistatus <key> <text>`: test stand-in for a Pi extension's setStatus, one
        // line per `/pistatus` (each line of the prompt); no text clears the key.
        for line in req.text.lines() {
            let Some(rest) = line.trim().strip_prefix("/pistatus") else {
                continue;
            };
            let rest = rest.trim();
            let (key, text) = rest.split_once(' ').unwrap_or((rest, ""));
            if !key.is_empty() {
                let _ = tx.send(ProviderEvent::ExtensionStatus {
                    thread_id: req.thread_id.clone(),
                    key: key.to_string(),
                    text: text.trim().to_string(),
                });
            }
        }
        // `/hang`: the turn never ends, so the thread stays "Working" (Working shelf).
        // [threads-B] `/hang /workflow`: the workflow block is sent first, then the turn hangs.
        if lower.contains("/hang") && !lower.contains("/workflow") {
            let keep = tx.clone();
            tokio::spawn(async move {
                let _keep = keep;
                std::future::pending::<()>().await;
            });
            return Ok(());
        }

        // Special interactive card triggers for 1-to-1 verification
        if lower.contains("/approve") {
            let req_id = format!("apr_{}", uuid::Uuid::now_v7().simple());
            let (rtx, rrx) = oneshot::channel();
            self.pending_resolvers.lock().insert(req_id.clone(), rtx);
            let _ = tx.send(ProviderEvent::RequestOpened {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                item: TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 1,
                    updated_at_ms: now + 1,
                    kind: TurnItemKind::ApprovalRequest {
                        request_id: req_id.clone(),
                        title: "Exécuter la commande shell".into(),
                        // [threads-B2] `/approve long` (or `long1`): command past T3's 100 000 shown characters,
                        // cut in the middle by the card (PendingApprovalCard "… N characters in the middle").
                        command: Some(if lower.contains("/approve long") {
                            let total: usize = if lower.contains("/approve long1") {
                                100_001
                            } else {
                                100_250
                            };
                            let head = "echo START ";
                            let tail = " END-OF-COMMAND";
                            format!(
                                "{head}{}{tail}",
                                "x".repeat(total - head.len() - tail.len())
                            )
                        } else {
                            "git push origin main".into()
                        }),
                        hook_digest: Some("b3a1f90c7d2e4411".into()),
                        subagent_name: None,
                        decision: None,
                        preview_path: None,
                        preview_target: None,
                    },
                },
            });
            let outcome = tokio::time::timeout(std::time::Duration::from_secs(300), rrx).await;
            let note = match outcome {
                Ok(Ok((true, _))) => "Commande approuvée et exécutée.",
                Ok(Ok((false, _))) => "Commande refusée par l'utilisateur.",
                _ => "Délai d'approbation expiré.",
            };
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now_ms(),
                updated_at_ms: now_ms(),
                kind: TurnItemKind::AssistantMessage {
                    text: note.into(),
                    streaming: false,
                },
            }));
            let _ = tx.send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            });
            return Ok(());
        }

        if lower.contains("/question") {
            let req_id = format!("ask_{}", uuid::Uuid::now_v7().simple());
            let (rtx, rrx) = oneshot::channel();
            self.pending_resolvers.lock().insert(req_id.clone(), rtx);
            let _ = tx.send(ProviderEvent::RequestOpened {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                item: TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 1,
                    updated_at_ms: now + 1,
                    kind: if lower.contains("/question form") {
                        // Plusieurs questions d'un coup (T3 `pendingUserInput.questions`).
                        replay_question_form(req_id)
                    } else if lower.contains("/question multi") {
                        // Question à choix multiples (T3 "Select all that apply").
                        TurnItemKind::UserInputRequest {
                            request_id: req_id,
                            prompt: "Quelles plateformes livrer dans cette version ?".into(),
                            options: vec!["iOS".into(), "macOS".into(), "Web".into()],
                            answer: None,
                            answer_attachments: vec![],
                            multi_select: true,
                            questions: vec![],
                            answers: Default::default(),
                            dismissible: false,
                        }
                    } else {
                        TurnItemKind::UserInputRequest {
                            request_id: req_id,
                            prompt: "Quel transport privilégier sur réseau mobile ?".into(),
                            options: vec![
                                "QUIC 0-RTT (Recommandé)".into(),
                                "WebSocket binaire zstd".into(),
                            ],
                            answer: None,
                            answer_attachments: vec![],
                            multi_select: false,
                            questions: vec![],
                            answers: Default::default(),
                            dismissible: false,
                        }
                    },
                },
            });
            let ans = tokio::time::timeout(std::time::Duration::from_secs(300), rrx)
                .await
                .ok()
                .and_then(|r| r.ok())
                .and_then(|(_, t)| t)
                .unwrap_or_else(|| "QUIC 0-RTT".into());
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now_ms(),
                updated_at_ms: now_ms(),
                kind: TurnItemKind::AssistantMessage {
                    text: if ans.contains('\n') {
                        format!("Réponses enregistrées :\n\n{ans}")
                    } else {
                        format!("Choix enregistré : **{ans}**.")
                    },
                    streaming: false,
                },
            }));
            let _ = tx.send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            });
            return Ok(());
        }

        if lower.contains("/plan") || req.interaction_mode == InteractionMode::Plan {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 1,
                updated_at_ms: now + 1,
                kind: TurnItemKind::ProposedPlan {
                    title: "Plan d'exécution Fondation".into(),
                    markdown: "1. Vérifier le statut Git et les tests Rust\n2. Appliquer la modification ciblée\n3. Capturer un checkpoint et valider sur macOS/iOS".into(),
                    approved: None,
                },
            }));
        }

        if lower.contains("/html") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::HtmlVisual {
                    title: "Latence moyenne Fondation".into(),
                    // `/html broken`: a render with no document (T3 "Page unavailable" / "Reload <title>").
                    html: if lower.contains("/html broken") { String::new() } else { "<div style='font-family:-apple-system;padding:12px;color:#ECEBE8;background:#171715;border-radius:10px'><strong>Cold start:</strong> 29.9 ms · <strong>RSS:</strong> 10.9 MiB</div>".into() },
                    height_px: 72,
                },
            }));
        }

        // `/createdthread` and `/sidechat`: a tool created another thread (T3 `thread_created`,
        // "Created thread · <title>" + "Open chat"). The daemon creates the target thread.
        if lower.contains("/createdthread") || lower.contains("/sidechat") {
            let side_chat = lower.contains("/sidechat");
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::CreatedThread {
                    target_thread_id: format!("thr_{}", uuid::Uuid::now_v7().simple()),
                    title: Some(if side_chat {
                        "Side chat".into()
                    } else {
                        "Investigate flaky test".into()
                    }),
                    side_chat,
                    environment_id: None,
                },
            }));
        }

        // `/linkedthread <environment_id> <thread_id>`: a tool started a thread on a linked environment
        // (T3 thread link to another environment, opened read-only through the link).
        if let Some(rest) = req.text.split("/linkedthread").nth(1) {
            let mut words = rest.split_whitespace();
            if let (Some(env), Some(thread)) = (words.next(), words.next()) {
                let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                    id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 2,
                    updated_at_ms: now + 2,
                    kind: TurnItemKind::CreatedThread {
                        target_thread_id: thread.into(),
                        title: Some("Run integration tests".into()),
                        side_chat: false,
                        environment_id: Some(env.into()),
                    },
                }));
            }
        }

        // `/image`: an answer with a Markdown image that needs no server (data URL), so the media
        // menu (Copy URL / Save image) stays checkable whatever daemon runs.
        if lower.contains("/image") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::AssistantMessage {
                    text: format!("Here is the chart:\n\n![Latency chart](data:image/png;base64,{REPLAY_CHART_PNG_B64})\n"),
                    streaming: false,
                },
            }));
            // Final answer of the turn, so the image is not folded into the work log.
            let _ = tx.send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            });
            return Ok(());
        }

        // `/mcpsignin <server>`: an MCP server of the turn needs a sign-in (T3 system notice with
        // `mcpSignIn`, row "<server> needs a sign-in" that opens the sign-in sheet). Message format of the
        // clients: "<server>\n<summary>".
        if lower.contains("/mcpsignin") {
            let server = req
                .text
                .split_whitespace()
                .skip_while(|w| !w.to_lowercase().starts_with("/mcpsignin"))
                .nth(1)
                .unwrap_or("docs")
                .to_string();
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::SystemNotice {
                    level: "mcp_sign_in".into(),
                    message: format!("{server}\n{server} needs a sign-in"),
                },
            }));
        }

        // `/linkrequest` (and `/linkrequest url`): the agent asks the user to link a machine
        // (T3 `link_request`, "Link a machine to this environment" / "Link <host> to this environment").
        if lower.contains("/linkrequest") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::LinkRequest {
                    request_id: format!("req_{}", uuid::Uuid::now_v7().simple()),
                    hint: "I need to run the integration tests on your build machine.".into(),
                    approved: None,
                    url: lower
                        .contains("/linkrequest url")
                        .then(|| "https://build-box.tailnet.ts.net".into()),
                },
            }));
        }

        // `/mcpapp`: an MCP tool call that returns an app document (T3 `McpAppWebView`): the app can ask
        // for full screen or close itself ("The <server> app was closed" + "Show app").
        if lower.contains("/mcpapp") {
            let html = "<!doctype html><html><body style='margin:0;font-family:-apple-system;background:#171715;color:#ECEBE8'>\
<div style='padding:12px'><strong>Build times</strong><p>main 4m 12s · feature 3m 58s</p>\
<button id='fs' onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:2,method:'ui/request-display-mode',params:{mode:'fullscreen'}},'*')\">Full screen</button> \
<button id='close' onclick=\"window.parent.postMessage({jsonrpc:'2.0',method:'ui/notifications/request-teardown',params:{}},'*')\">Close app</button> \
<button id='link' onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:3,method:'ui/open-link',params:{url:'https://example.com/builds'}},'*')\">Open report</button> \
<button id='save' onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:4,method:'ui/download-file',params:{contents:[{type:'resource',resource:{uri:'file:///build-times.csv',mimeType:'text/csv',text:'branch,seconds\\nmain,252\\nfeature,238\\n'}}]}},'*')\">Save CSV</button> \
<button id='leave' onclick=\"location.href='https://example.com/'\">Leave page</button>\
</div></body></html>";
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::DynamicTool {
                    name: "show_build_times".into(),
                    summary: "Build times chart".into(),
                    status: "completed".into(),
                    server: Some("charts".into()),
                    app_html: Some(html.into()),
                },
            }));
        }

        // `/feedbackrequest`: the agent asks to send a feedback report (T3 `FeedbackRequestCard`):
        // report fields and an outline of the recent turns for "Include the conversation".
        if lower.contains("/feedbackrequest") {
            use fondation_protocol::{FeedbackPreview, FeedbackTrace, FeedbackTraceEntry};
            let entry = |turn: u32,
                         t: &str,
                         tool: Option<&str>,
                         outcome: Option<&str>,
                         ms: Option<u64>,
                         len: Option<u32>,
                         text: Option<&str>| {
                FeedbackTraceEntry {
                    entry_type: t.into(),
                    turn,
                    tool: tool.map(String::from),
                    outcome: outcome.map(String::from),
                    duration_ms: ms,
                    length: len,
                    text: text.map(String::from),
                }
            };
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::FeedbackRequest {
                    request_id: format!("fbr_{}", uuid::Uuid::now_v7().simple()),
                    prompt: "The file search tool ignores .gitignore.".into(),
                    response: None,
                    preview: Some(FeedbackPreview {
                        kind: "bug".into(),
                        subject: "File search tool".into(),
                        expected: "Results skip files listed in .gitignore.".into(),
                        actual: "Results include build output under target/.".into(),
                        workaround: "Filtered the paths by hand.".into(),
                    }),
                    trace: Some(FeedbackTrace {
                        turns: 2,
                        text_turns: 1,
                        truncated: false,
                        entries: vec![
                            entry(1, "user", None, None, None, Some(15), None),
                            entry(
                                1,
                                "tool",
                                Some("file_search"),
                                Some("ok"),
                                Some(1200),
                                None,
                                None,
                            ),
                            entry(
                                2,
                                "agent",
                                None,
                                None,
                                None,
                                Some(35),
                                Some("Found it in target/ and in config/."),
                            ),
                        ],
                    }),
                },
            }));
        }

        // `/handoff` (and `/handoff none`): the agent asks to move the thread to another machine
        // (T3 `HandoffRequestCard`); `none` = this machine has no linked machines.
        if lower.contains("/handoff") {
            let candidates = if lower.contains("/handoff none") {
                vec![]
            } else {
                vec![
                    fondation_protocol::HandoffCandidate {
                        environment_id: "env_build_box".into(),
                        label: "Build box".into(),
                        linked: true,
                        has_project: true,
                        can_clone: false,
                        reason: None,
                    },
                    fondation_protocol::HandoffCandidate {
                        environment_id: "env_studio".into(),
                        label: "Studio Mac".into(),
                        linked: false,
                        has_project: true,
                        can_clone: false,
                        reason: None,
                    },
                ]
            };
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::HandoffRequest {
                    request_id: format!("req_{}", uuid::Uuid::now_v7().simple()),
                    target_env_id: String::new(),
                    status: "pending".into(),
                    candidates,
                },
            }));
        }

        // `/workflow`: opening block of a scripted workflow (T3 `workflowOpening`): phases, members
        // that open their thread, and the script behind "Show full script".
        if lower.contains("/workflow") {
            let member = |title: &str, status: &str, progress: Option<&str>| {
                fondation_protocol::WorkflowMember {
                    id: format!("wfm_{}", uuid::Uuid::now_v7().simple()),
                    title: title.into(),
                    status: status.into(),
                    progress: progress.map(String::from),
                    child_thread_id: Some(format!("thr_{}", uuid::Uuid::now_v7().simple())),
                }
            };
            let script = (1..=24)
                .map(|i| format!("step {i}: agent(\"phase-{}\", brief_{i})", (i - 1) / 8 + 1))
                .collect::<Vec<_>>()
                .join("\n");
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::WorkflowOpening {
                    workflow: fondation_protocol::WorkflowOpening {
                        title: "Release notes".into(),
                        description: Some(
                            "Collect the merged changes, then write the notes.".into(),
                        ),
                        agents: Some("3 agents".into()),
                        phases: vec![
                            fondation_protocol::WorkflowPhase {
                                title: "Research".into(),
                                members: vec![
                                    member(
                                        "Scan merged PRs",
                                        "completed",
                                        Some("Found 12 merged pull requests"),
                                    ),
                                    member(
                                        "Read changelog",
                                        "running",
                                        Some("Reading CHANGELOG.md"),
                                    ),
                                ],
                            },
                            fondation_protocol::WorkflowPhase {
                                title: "Write".into(),
                                members: vec![member("Draft notes", "pending", None)],
                            },
                            // A phase whose agents have not started yet (T3 "No agents yet").
                            fondation_protocol::WorkflowPhase {
                                title: "Publish".into(),
                                members: vec![],
                            },
                        ],
                        unphased_members: vec![],
                        script,
                    },
                },
            }));
        }

        if lower.contains("/hang") {
            let keep = tx.clone();
            tokio::spawn(async move {
                let _keep = keep;
                std::future::pending::<()>().await;
            });
            return Ok(());
        }

        if lower.contains("/todo") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 2,
                updated_at_ms: now + 2,
                kind: TurnItemKind::TodoList {
                    items: vec![
                        TodoEntry {
                            title: "Compiler le workspace Rust".into(),
                            status: "done".into(),
                        },
                        TodoEntry {
                            title: "Connecter le flux WebSocket temps réel".into(),
                            status: "done".into(),
                        },
                        TodoEntry {
                            title: "Valider macOS & iOS Simulator".into(),
                            status: "in_progress".into(),
                        },
                    ],
                },
            }));
        }

        let cmd_id = format!("cmd_{}", uuid::Uuid::now_v7().simple());
        // `/toolfail` : la commande échoue (exit 101, "tool call failed") ; `/bigoutput` : sortie plus
        // grande que le tampon du daemon (début perdu, "Earlier output not shown").
        let tool_fails = lower.contains("/toolfail");
        let big_output = lower.contains("/bigoutput");
        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now + 3,
            updated_at_ms: now + 3,
            kind: TurnItemKind::CommandExecution {
                command_id: cmd_id.clone(),
                command: if big_output {
                    "cargo build -vv".into()
                } else {
                    "cargo test -p fondation-protocol".into()
                },
                cwd: Some(req.cwd.display().to_string()),
                exit_code: Some(if tool_fails { 101 } else { 0 }),
                duration_ms: Some(12),
            },
        }));
        let data: Vec<u8> = if tool_fails {
            b"running 2 tests\ntest tests::wire_frame_roundtrip_and_compression ... FAILED\ntest result: FAILED. 1 passed; 1 failed\nerror: test failed, to rerun pass `-p fondation-protocol --lib`\n".to_vec()
        } else if big_output {
            (0..24_000)
                .map(|i| format!("   Compiling crate-{i:05} v0.1.0 (verbose build line padding)\n"))
                .collect::<String>()
                .into_bytes()
        } else {
            b"running 2 tests\ntest tests::capability_clamp_never_emulates_unsupported_mode ... ok\ntest tests::wire_frame_roundtrip_and_compression ... ok\ntest result: ok. 2 passed; 0 failed\n".to_vec()
        };
        let _ = tx.send(ProviderEvent::CommandOutput {
            command_id: cmd_id,
            data,
        });
        // `/filechange` : ajoute une modification de fichier (carte outil dépliable, "Open diff").
        if lower.contains("/filechange") {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now + 4,
                updated_at_ms: now + 4,
                kind: TurnItemKind::FileChange {
                    path: "src/lib.rs".into(),
                    added: 12,
                    removed: 3,
                    status: "modified".into(),
                },
            }));
        }

        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        // `/echo <markdown>` rejoue mot pour mot la réponse donnée (fixtures de parité visuelle).
        let trimmed = req.text.trim_start();
        // FONDATION_REPLAY_FIXTURES=<fichier JSON {prompt: réponse}> pour des réponses scriptées.
        let fixture = std::env::var("FONDATION_REPLAY_FIXTURES")
            .ok()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|raw| {
                serde_json::from_str::<std::collections::HashMap<String, String>>(&raw).ok()
            })
            .and_then(|m| m.get(req.text.trim()).cloned());
        let reply = if let Some(f) = fixture {
            f
        } else if let Some(rest) = trimmed.strip_prefix("/echo") {
            rest.trim_start_matches([' ', '\n']).to_string()
        } else {
            format!(
                "[Replay] Exécuté sur `{}` ({:?}) pour : « {} ».\n\nToutes les assertions déterministes sont validées par `fondationd`.",
                req.cwd.display(),
                req.runtime_mode,
                req.text
            )
        };
        // FONDATION_REPLAY_STREAM_CHARS=<n> (opt-in, perf benches): stream the reply in
        // n-char chunks like a real provider (same item id, `streaming: true`), pausing
        // FONDATION_REPLAY_STREAM_DELAY_MS (default 0) between chunks.
        let stream_chars = std::env::var("FONDATION_REPLAY_STREAM_CHARS")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .filter(|n| *n > 0);
        if let Some(step) = stream_chars {
            let delay = std::env::var("FONDATION_REPLAY_STREAM_DELAY_MS")
                .ok()
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(0);
            let chars: Vec<(usize, char)> = reply.char_indices().collect();
            let mut shown = step;
            while shown < chars.len() {
                let end = chars[shown].0;
                let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                    id: msg_id.clone(),
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    ordinal: 0,
                    created_at_ms: now + 4,
                    updated_at_ms: now_ms(),
                    kind: TurnItemKind::AssistantMessage {
                        text: reply[..end].to_string(),
                        streaming: true,
                    },
                }));
                if delay > 0 {
                    tokio::time::sleep(std::time::Duration::from_millis(delay)).await;
                }
                shown += step;
            }
        }
        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
            id: msg_id,
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now + 4,
            updated_at_ms: if stream_chars.is_some() {
                now_ms().max(now + 4)
            } else {
                now + 4
            },
            kind: TurnItemKind::AssistantMessage {
                text: reply,
                streaming: false,
            },
        }));
        // `/tokens`: the turn reports usage like a real provider (usage ledger tests).
        if lower.contains("/tokens") {
            let _ = tx.send(ProviderEvent::TurnUsage {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                usage: TurnUsage {
                    input_tokens: 1_200,
                    output_tokens: 340,
                    cache_read_tokens: 8_000,
                    cache_write_tokens: 500,
                    reasoning_tokens: 0,
                    cost_usd: 0.0,
                    model: Some("claude-sonnet-4-5".into()),
                },
            });
        }

        let _ = tx.send(ProviderEvent::TurnCompleted {
            thread_id: req.thread_id,
            run_id: req.run_id,
        });
        Ok(())
    }

    async fn cancel_turn(&self, _thread_id: &str) -> Result<(), ProviderError> {
        Ok(())
    }

    async fn resolve_request(
        &self,
        _thread_id: &str,
        request_id: &str,
        approved: bool,
        text: Option<String>,
    ) -> Result<(), ProviderError> {
        if let Some(tx) = self.pending_resolvers.lock().remove(request_id) {
            let _ = tx.send((approved, text));
        }
        Ok(())
    }
}

// ── 2. Native Claude Code CLI Adapter (`claude -p --verbose --output-format stream-json`) ──

/// How long a turn waits for the CLI to exit once it sent a good `result`.
const CLAUDE_RESULT_WAIT: std::time::Duration = std::time::Duration::from_secs(2);
/// How long a CLI that outlived its `result` may keep running before it is killed.
const CLAUDE_EXIT_GRACE: std::time::Duration = std::time::Duration::from_secs(120);
/// How long a turn waits for the CLI to exit after an error `result` (its exit code and stderr
/// help classify the failure). Past it the process exits in the background.
const CLAUDE_ERROR_EXIT_WAIT: std::time::Duration = std::time::Duration::from_secs(10);
/// How long a turn waits for a CLI whose stdout closed without any `result`.
const CLAUDE_NO_RESULT_EXIT_WAIT: std::time::Duration = std::time::Duration::from_secs(30);
/// After a `result` with steered messages written during the turn: how long the CLI has to start
/// a next turn for them. Nothing in that time means the turn already took them in.
const CLAUDE_STEER_FOLLOW_UP: std::time::Duration = std::time::Duration::from_secs(20);

/// Stdin of a running Claude turn and the number of steered messages written to it since its
/// last `result`.
struct ClaudeLive {
    stdin: claude_permissions::SharedStdin,
    steers: Arc<std::sync::atomic::AtomicUsize>,
}

/// Drains the output of a CLI that gave its `result` but did not exit, and kills it after
/// [`CLAUDE_EXIT_GRACE`]: never a process left behind, never a full pipe that blocks it.
fn reap_after_result(
    mut child: tokio::process::Child,
    mut stdout: BufReader<tokio::process::ChildStdout>,
) {
    tokio::spawn(async move {
        let wait = async {
            let _ = tokio::io::copy(&mut stdout, &mut tokio::io::sink()).await;
            child.wait().await
        };
        if tokio::time::timeout(CLAUDE_EXIT_GRACE, wait).await.is_err() {
            tracing::warn!("claude_exit_after_result_killed");
            let _ = child.kill().await;
        }
    });
}

/// How one `claude -p` process ended.
struct ClaudeRunOutcome {
    success: bool,
    exit_code: Option<i32>,
    rate_limited: bool,
    /// `--resume` named a session the CLI does not have ("No conversation found").
    resume_missing: bool,
    /// Error text of an `is_error` result line.
    result_error: Option<String>,
    stderr_tail: String,
}

pub struct ClaudeCliAdapter {
    id: String,
    label: String,
    binary: PathBuf,
    default_model: Option<String>,
    running_pids: Mutex<HashMap<String, u32>>,
    /// T3 "Claude accounts": a CLAUDE_CONFIG_DIR folder already signed in on this machine.
    config_dir: Option<PathBuf>,
    /// `claude --version` of the last health check: models whose manifest `minVersion` is above it
    /// are left out of the picker.
    cli_version: Mutex<Option<String>>,
    /// Tool approvals waiting for the user (`--permission-prompt-tool stdio`).
    permissions: claude_permissions::PermissionRegistry,
    /// Stdin of each running turn, for steered messages.
    live: Mutex<HashMap<String, ClaudeLive>>,
}

impl ClaudeCliAdapter {
    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            label: "Claude Code".into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("claude")),
            // T3 manifest `providers.claudeAgent.defaults.chat` (Opus 5.5 today).
            default_model: model_catalog::default_model("claudeAgent"),
            running_pids: Mutex::new(HashMap::new()),
            config_dir: None,
            cli_version: Mutex::new(None),
            permissions: Default::default(),
            live: Mutex::new(HashMap::new()),
        }
    }

    /// Reads `CLAUDE_CONFIG_DIR=<path>` from the instance args (`~` expands to $HOME).
    pub fn with_config_dir_from_args(mut self, args: &[String]) -> Self {
        self.config_dir = claude_config_dir_from_args(args);
        self
    }

    /// One `claude -p` process for `req`, resuming `resume` when given. Streams items to `tx`
    /// and reports how the process ended; `run_turn` turns that into TurnCompleted/TurnFailed.
    /// Every ending (error paths included) clears the thread's pid, stdin and open cards.
    async fn run_claude_once(
        &self,
        req: &TurnRequest,
        resume: Option<&str>,
        tx: &mpsc::UnboundedSender<ProviderEvent>,
        turn_started: &mut bool,
    ) -> Result<ClaudeRunOutcome, ProviderError> {
        let out = self.run_claude_process(req, resume, tx, turn_started).await;
        self.running_pids.lock().remove(&req.thread_id);
        self.live.lock().remove(&req.thread_id);
        let gone = self.permissions.clear_thread(&req.thread_id);
        close_question_cards(gone, tx);
        out
    }

    async fn run_claude_process(
        &self,
        req: &TurnRequest,
        resume: Option<&str>,
        tx: &mpsc::UnboundedSender<ProviderEvent>,
        turn_started: &mut bool,
    ) -> Result<ClaudeRunOutcome, ProviderError> {
        let mut cmd = Command::new(exe(&self.binary));
        // The account is the instance's, never the daemon's: a daemon started from a Claude Code
        // shell would otherwise hand that shell's account folder to the default instance.
        for var in claude_session::INHERITED_ENV_REMOVED {
            cmd.env_remove(var);
        }
        if let Some(dir) = &self.config_dir {
            cmd.env("CLAUDE_CONFIG_DIR", dir);
        }
        cmd.envs(req.env.iter().cloned());
        cmd.current_dir(&req.cwd)
            .args(["-p", "--verbose", "--output-format", "stream-json"])
            // Hook start and end lines: a slow hook is shown as such, not as a dead turn.
            .arg("--include-hook-events")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        if let Some(sid) = resume {
            cmd.args(["--resume", sid]);
        }

        // T3 always sends a model: without one in the turn, the instance default (the model the
        // picker shows), never the CLI's own default. Aliases and display names become slugs.
        let model = claude_turn_model(req.model_id.as_deref(), self.default_model.as_deref());
        if let Some(m) = model.as_deref() {
            cmd.args(["--model", m]);
        }
        cmd.args(claude_option_args_for(
            model.as_deref(),
            req.model_options.as_ref(),
        ));
        cmd.args(session_mcp::claude_args(&req.session_mcp));

        // The prompt goes in on stdin and tool approvals come back through it: a print-mode CLI
        // without a prompt tool refuses every call that needs approval on its own.
        cmd.args(claude_permissions::permission_args(
            req.runtime_mode,
            req.interaction_mode,
        ));

        let prompt = req.prompt_text();

        // An early return (`?` below) or a dropped turn future must not leave the CLI running.
        cmd.kill_on_drop(true);
        let mut child = cmd
            .spawn()
            .map_err(|e| ProviderError::Unavailable(e.to_string()))?;
        if let Some(pid) = child.id() {
            self.running_pids.lock().insert(req.thread_id.clone(), pid);
        }
        let stdin: claude_permissions::SharedStdin =
            Arc::new(tokio::sync::Mutex::new(child.stdin.take()));
        claude_permissions::write_line(&stdin, &claude_permissions::user_message_line(&prompt))
            .await;
        let steers = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        self.live.lock().insert(
            req.thread_id.clone(),
            ClaudeLive {
                stdin: Arc::clone(&stdin),
                steers: Arc::clone(&steers),
            },
        );
        // Tool items by `tool_use_id`, so a refused call can be marked on its own row.
        let mut tool_items: HashMap<String, TurnItem> = HashMap::new();

        // Drained in the background: the error banner shows its tail, and a chatty CLI never
        // blocks on a full pipe.
        let stderr_task = child
            .stderr
            .take()
            .map(|e| tokio::spawn(claude_session::read_stderr_tail(e)));

        if !*turn_started {
            *turn_started = true;
            let _ = tx.send(ProviderEvent::TurnStarted {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
            });
        }

        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing stdout".into()))?;
        let mut stdout = BufReader::new(stdout);
        let mut line_buf = Vec::new();
        let mut read_error = None;
        // Text of the turn, one row per segment: a tool call closes the segment and the text
        // after it opens a new row, so text and tools keep their true order (like T3). Text
        // blocks of one segment are paragraphs of the same row.
        let mut msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let mut accumulated = String::new();
        let mut any_text = false;
        let mut rate_limited = false;
        let mut result_error: Option<String> = None;
        let mut resume_missing = false;
        let mut usage = turn_usage::ClaudeUsageTracker::default();
        let mut hooks = claude_hooks::HookTracker::default();
        // A `result` line without `is_error`: the turn is over, whatever the CLI still does.
        let mut finished_ok = false;
        // Any `result` line, error or not.
        let mut got_result = false;
        // Reset time of the last `rate_limit_event` that blocked the account.
        let mut limit_reset: Option<i64> = None;
        let mut skipped = 0usize;
        let mut skipped_shown = 0usize;
        // A `result` came while steered messages were outstanding: the CLI may run them next.
        let mut follow_up = false;

        loop {
            let next = line_reader::next_line_counted(
                &mut stdout,
                &mut line_buf,
                line_reader::MAX_LINE_BYTES,
                &mut skipped,
            );
            let read = if follow_up {
                match tokio::time::timeout(CLAUDE_STEER_FOLLOW_UP, next).await {
                    Ok(r) => r,
                    // No next turn: the steered text went into the finished one.
                    Err(_) => break,
                }
            } else {
                next.await
            };
            let line = match read {
                Ok(Some(line)) => line,
                Ok(None) => break,
                Err(e) => {
                    read_error = Some(e);
                    break;
                }
            };
            follow_up = false;
            if skipped > skipped_shown {
                skipped_shown = skipped;
                let _ = tx.send(oversized_line_notice(req, "Claude Code"));
            }
            if line.trim().is_empty() {
                continue;
            }
            if let Ok(val) = serde_json::from_str::<Value>(&line) {
                usage.observe(&val);
                if let Some(at) = claude_session::rate_limit_event_reset_ms(&val, now_ms()) {
                    limit_reset = Some(at);
                }
                // A failed `--resume` echoes the missing session id: never bind it again.
                let resume_failed = val.get("type").and_then(Value::as_str) == Some("result")
                    && claude_session::is_resume_not_found(&val);
                if resume_failed {
                    resume_missing = true;
                }
                if let Some(sid) = val
                    .get("session_id")
                    .and_then(Value::as_str)
                    .filter(|_| !resume_failed)
                {
                    let _ = tx.send(ProviderEvent::SessionBound {
                        thread_id: req.thread_id.clone(),
                        session_id: sid.to_string(),
                    });
                }

                if let Some(change) = hooks.observe(&val) {
                    let status = match change {
                        claude_hooks::HookChange::Started { event, status } => {
                            // Stop hooks run after the final text: that text is done now, so
                            // its row stops streaming while the hook runs. A hook that asks to
                            // continue gets the next text in a new row.
                            if event == "Stop" && !accumulated.is_empty() {
                                let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                    id: msg_id.clone(),
                                    thread_id: req.thread_id.clone(),
                                    run_id: req.run_id.clone(),
                                    ordinal: 0,
                                    created_at_ms: now_ms(),
                                    updated_at_ms: now_ms(),
                                    kind: TurnItemKind::AssistantMessage {
                                        text: std::mem::take(&mut accumulated),
                                        streaming: false,
                                    },
                                }));
                                msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
                            }
                            status
                        }
                        claude_hooks::HookChange::Ended { status } => status,
                    };
                    let _ = tx.send(ProviderEvent::ExtensionStatus {
                        thread_id: req.thread_id.clone(),
                        key: claude_hooks::HOOK_STATUS_KEY.into(),
                        text: status,
                    });
                    continue;
                }

                let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
                // The CLI's own error text ("Not logged in · Please run /login") comes as a synthetic
                // assistant message before the error result: the failure row says it, not a reply.
                let api_error_message =
                    val.get("is_api_error_message").and_then(Value::as_bool) == Some(true);
                // A sub-agent's own lines (Task tool): its text and tools are not the reply.
                let sub_agent = val.get("parent_tool_use_id").is_some_and(|p| !p.is_null());
                match kind {
                    "assistant" | "user" if sub_agent => {}
                    "assistant" if api_error_message => {}
                    "assistant" => {
                        if let Some(blocks) =
                            val.pointer("/message/content").and_then(Value::as_array)
                        {
                            for b in blocks {
                                match b.get("type").and_then(Value::as_str) {
                                    Some("thinking") => {
                                        // Redacted or empty thinking blocks get no row.
                                        if let Some(thinking) = b
                                            .get("thinking")
                                            .and_then(Value::as_str)
                                            .filter(|t| !t.trim().is_empty())
                                        {
                                            let _ =
                                                tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                                    id: format!(
                                                        "itm_{}",
                                                        uuid::Uuid::now_v7().simple()
                                                    ),
                                                    thread_id: req.thread_id.clone(),
                                                    run_id: req.run_id.clone(),
                                                    ordinal: 0,
                                                    created_at_ms: now_ms(),
                                                    updated_at_ms: now_ms(),
                                                    kind: TurnItemKind::Reasoning {
                                                        text: thinking.to_string(),
                                                        duration_ms: None,
                                                        collapsed: true,
                                                    },
                                                }));
                                        }
                                    }
                                    Some("text") => {
                                        if let Some(t) = b.get("text").and_then(Value::as_str) {
                                            // Each text block (before a tool, after it) is its
                                            // own paragraph, not glued to the previous one
                                            // ("relance sûre.La commande", pilot 2026-12-15).
                                            if !accumulated.is_empty() && !t.is_empty() {
                                                accumulated.push_str("\n\n");
                                            }
                                            accumulated.push_str(t);
                                            any_text |= !t.is_empty();
                                            let _ =
                                                tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                                    id: msg_id.clone(),
                                                    thread_id: req.thread_id.clone(),
                                                    run_id: req.run_id.clone(),
                                                    ordinal: 0,
                                                    created_at_ms: now_ms(),
                                                    updated_at_ms: now_ms(),
                                                    kind: TurnItemKind::AssistantMessage {
                                                        text: accumulated.clone(),
                                                        streaming: true,
                                                    },
                                                }));
                                        }
                                    }
                                    Some("tool_use") => {
                                        // The text so far is done: its row stops streaming
                                        // and the text after this tool gets its own row.
                                        if !accumulated.is_empty() {
                                            let _ =
                                                tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                                    id: msg_id.clone(),
                                                    thread_id: req.thread_id.clone(),
                                                    run_id: req.run_id.clone(),
                                                    ordinal: 0,
                                                    created_at_ms: now_ms(),
                                                    updated_at_ms: now_ms(),
                                                    kind: TurnItemKind::AssistantMessage {
                                                        text: std::mem::take(&mut accumulated),
                                                        streaming: false,
                                                    },
                                                }));
                                            msg_id =
                                                format!("itm_{}", uuid::Uuid::now_v7().simple());
                                        }
                                        let tool_name =
                                            b.get("name").and_then(Value::as_str).unwrap_or("tool");
                                        // The question form gets its own card (control request),
                                        // with the answers once given: no tool row.
                                        if tool_name == claude_questions::TOOL_NAME {
                                            continue;
                                        }
                                        let tool_id = b
                                            .get("id")
                                            .and_then(Value::as_str)
                                            .unwrap_or("cmd")
                                            .to_string();
                                        let input = b.get("input").cloned().unwrap_or(json!({}));
                                        let tool_key = tool_id.clone();
                                        let item_kind = match tool_name {
                                            "Bash" => TurnItemKind::CommandExecution {
                                                command_id: tool_id,
                                                command: input
                                                    .get("command")
                                                    .and_then(Value::as_str)
                                                    .unwrap_or("")
                                                    .to_string(),
                                                cwd: Some(req.cwd.display().to_string()),
                                                exit_code: None,
                                                duration_ms: None,
                                            },
                                            "Edit" | "Write" | "MultiEdit" => {
                                                let (added, removed) =
                                                    claude_tools::edit_line_counts(
                                                        tool_name, &input,
                                                    );
                                                TurnItemKind::FileChange {
                                                    path: input
                                                        .get("file_path")
                                                        .and_then(Value::as_str)
                                                        .unwrap_or("file")
                                                        .to_string(),
                                                    added,
                                                    removed,
                                                    status: "modified".into(),
                                                }
                                            }
                                            "Grep" | "Glob" => TurnItemKind::FileSearch {
                                                query: input
                                                    .get("pattern")
                                                    .and_then(Value::as_str)
                                                    .unwrap_or("*")
                                                    .to_string(),
                                                matches: 0,
                                            },
                                            "WebSearch" | "WebFetch" => TurnItemKind::WebSearch {
                                                query: input
                                                    .get("query")
                                                    .or_else(|| input.get("url"))
                                                    .and_then(Value::as_str)
                                                    .unwrap_or("")
                                                    .to_string(),
                                                results: 0,
                                            },
                                            _ => TurnItemKind::DynamicTool {
                                                name: tool_name.to_string(),
                                                summary: input
                                                    .to_string()
                                                    .chars()
                                                    .take(120)
                                                    .collect(),
                                                status: "running".into(),
                                                server: None,
                                                app_html: None,
                                            },
                                        };
                                        let item = TurnItem {
                                            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                                            thread_id: req.thread_id.clone(),
                                            run_id: req.run_id.clone(),
                                            ordinal: 0,
                                            created_at_ms: now_ms(),
                                            updated_at_ms: now_ms(),
                                            kind: item_kind,
                                        };
                                        tool_items.insert(tool_key, item.clone());
                                        let _ = tx.send(ProviderEvent::ItemUpserted(item));
                                    }
                                    _ => {}
                                }
                            }
                        }
                    }
                    "user" => {
                        if let Some(blocks) =
                            val.pointer("/message/content").and_then(Value::as_array)
                        {
                            for b in blocks {
                                if b.get("type").and_then(Value::as_str) != Some("tool_result") {
                                    continue;
                                }
                                let Some(cid) = b.get("tool_use_id").and_then(Value::as_str) else {
                                    continue;
                                };
                                let content = claude_tools::result_text(b);
                                if !content.is_empty() {
                                    let _ = tx.send(ProviderEvent::CommandOutput {
                                        command_id: cid.to_string(),
                                        data: content.as_bytes().to_vec(),
                                    });
                                }
                                // The call is over: exit code, duration, final status. The item
                                // stays in `tool_items` so a denial can still mark it.
                                if let Some(item) = tool_items.get_mut(cid)
                                    && claude_tools::finish_item(item, b, &content, now_ms())
                                {
                                    let _ = tx.send(ProviderEvent::ItemUpserted(item.clone()));
                                }
                            }
                        }
                    }
                    "control_request" => {
                        self.on_control_request(req, &val, &stdin, tx).await;
                    }
                    "control_cancel_request" => {
                        if let Some(id) = val.get("request_id").and_then(Value::as_str) {
                            let gone = self.permissions.cancel_cli_request(id);
                            close_question_cards(gone, tx);
                        }
                    }
                    "result" => {
                        // The turn is over: closing stdin lets the CLI exit (after running any
                        // steered message it already read). Steers written before the close
                        // are counted: `steer_turn` counts under the stdin lock.
                        claude_permissions::close(&stdin).await;
                        let steered = steers.swap(0, std::sync::atomic::Ordering::SeqCst);
                        got_result = true;
                        self.mark_denials(req, &val, &mut tool_items, tx);
                        // Calls that never got a result (the turn ended first) stop spinning.
                        for item in tool_items.values_mut() {
                            if claude_tools::stop_unfinished(item, now_ms()) {
                                let _ = tx.send(ProviderEvent::ItemUpserted(item.clone()));
                            }
                        }
                        if val.get("is_error").and_then(Value::as_bool) == Some(true) {
                            result_error = claude_session::result_error_text(&val);
                            let err_msg = result_error.as_deref().unwrap_or("Claude error");
                            let lower = err_msg.to_ascii_lowercase();
                            // A pause with auto-resume only when the CLI says when the limit
                            // lifts; otherwise the turn fails as `rate_limit`.
                            let reset = claude_session::usage_limit_reset_ms(err_msg, now_ms())
                                .or(limit_reset);
                            if (lower.contains("rate limit") || lower.contains("usage limit"))
                                && let Some(reset_at_ms) = reset
                            {
                                rate_limited = true;
                                let _ = tx.send(ProviderEvent::UsageLimited {
                                    thread_id: req.thread_id.clone(),
                                    run_id: req.run_id.clone(),
                                    reset_at_ms,
                                });
                            }
                        } else if let Some(res) = val.get("result").and_then(Value::as_str) {
                            // `result` repeats the last text: used only when nothing streamed.
                            if !any_text {
                                accumulated = res.to_string();
                            }
                            if !accumulated.is_empty() {
                                let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                    id: msg_id.clone(),
                                    thread_id: req.thread_id.clone(),
                                    run_id: req.run_id.clone(),
                                    ordinal: 0,
                                    created_at_ms: now_ms(),
                                    updated_at_ms: now_ms(),
                                    kind: TurnItemKind::AssistantMessage {
                                        text: accumulated.clone(),
                                        streaming: false,
                                    },
                                }));
                            }
                        }
                        finished_ok = val.get("is_error").and_then(Value::as_bool) != Some(true);
                        if finished_ok && steered > 0 {
                            // The CLI may answer the steered text as a next turn: its text gets
                            // a new row, and the turn ends at that turn's `result`.
                            follow_up = true;
                            accumulated.clear();
                            any_text = false;
                            msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
                            continue;
                        }
                        // Error or not, the turn is over: no unbounded wait for the exit.
                        break;
                    }
                    _ => {}
                }
            }
        }

        claude_permissions::close(&stdin).await;
        // A CLI that ended mid-hook (killed, crashed) never sent the hook's end.
        if hooks.any_running() {
            let _ = tx.send(ProviderEvent::ExtensionStatus {
                thread_id: req.thread_id.clone(),
                key: claude_hooks::HOOK_STATUS_KEY.into(),
                text: String::new(),
            });
        }
        // Nobody reads stdout any more: a CLI still writing would block forever and `wait`
        // with it. Ending it turns the read failure into a visible failed turn.
        if let Some(e) = &read_error {
            tracing::warn!(thread_id = %req.thread_id, error = %e, "claude_stdout_read_failed");
            let _ = child.start_kill();
        }
        // After a `result` the CLI may still run SessionEnd hooks or stop MCP servers: the turn
        // ends after a bounded wait and the process gets [`CLAUDE_EXIT_GRACE`] in the background
        // to exit. Without a `result` stdout is closed, so the process is ending: still bounded.
        let wait = if finished_ok {
            CLAUDE_RESULT_WAIT
        } else if got_result {
            CLAUDE_ERROR_EXIT_WAIT
        } else {
            CLAUDE_NO_RESULT_EXIT_WAIT
        };
        let mut detached = false;
        let status = match tokio::time::timeout(wait, child.wait()).await {
            Ok(status) => status.ok(),
            Err(_) if got_result => {
                tracing::info!(thread_id = %req.thread_id, "claude_exit_after_result_detached");
                reap_after_result(child, stdout);
                detached = true;
                None
            }
            Err(_) => {
                tracing::warn!(thread_id = %req.thread_id, "claude_exit_without_result_killed");
                let _ = child.kill().await;
                None
            }
        };
        if let Some(code) = status
            .and_then(|s| s.code())
            .filter(|c| *c != 0 && finished_ok)
        {
            // The answer was delivered: a late non-zero exit (hook, MCP shutdown) is only logged.
            tracing::warn!(thread_id = %req.thread_id, exit_code = code, "claude_exit_nonzero_after_result");
        }
        // A grandchild (MCP server, background shell) that inherited stderr keeps it open after
        // the CLI exits: bound the wait so the turn still ends.
        let stderr_tail = match stderr_task {
            // Still running: its stderr stays open, the result line says enough.
            Some(t) if detached => {
                t.abort();
                String::new()
            }
            Some(mut t) => {
                match tokio::time::timeout(std::time::Duration::from_secs(5), &mut t).await {
                    Ok(tail) => tail.unwrap_or_default(),
                    Err(_) => {
                        t.abort();
                        String::new()
                    }
                }
            }
            None => String::new(),
        };
        if resume.is_some() && claude_session::text_says_resume_not_found(&stderr_tail) {
            resume_missing = true;
        }
        if let Some(usage) = usage.finish() {
            let _ = tx.send(ProviderEvent::TurnUsage {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                usage,
            });
        }
        let exited_ok = status.is_some_and(|s| s.success());
        let success = finished_ok || (!got_result && exited_ok);
        Ok(ClaudeRunOutcome {
            success,
            exit_code: status.and_then(|s| s.code()),
            rate_limited,
            resume_missing: resume.is_some() && resume_missing && !success,
            result_error,
            stderr_tail,
        })
    }
}

impl ClaudeCliAdapter {
    /// A `control_request` of the CLI: `can_use_tool` opens an approval card and waits for the
    /// user's answer (written back by `resolve_request`); other subtypes get an error answer so
    /// the CLI never waits on them.
    async fn on_control_request(
        &self,
        req: &TurnRequest,
        val: &Value,
        stdin: &claude_permissions::SharedStdin,
        tx: &mpsc::UnboundedSender<ProviderEvent>,
    ) {
        let Some(cli_id) = val.get("request_id").and_then(Value::as_str) else {
            return;
        };
        let request = val.get("request").cloned().unwrap_or(json!({}));
        if request.get("subtype").and_then(Value::as_str) != Some("can_use_tool") {
            let line = claude_permissions::control_error_line(cli_id, "unsupported request");
            claude_permissions::write_line(stdin, &line).await;
            return;
        }
        let tool_name = request
            .get("tool_name")
            .and_then(Value::as_str)
            .unwrap_or("tool")
            .to_string();
        let input = request.get("input").cloned().unwrap_or(json!({}));
        let tool_use_id = request
            .get("tool_use_id")
            .and_then(Value::as_str)
            .map(str::to_string);
        if tool_name == claude_questions::TOOL_NAME {
            let Some(questions) = claude_questions::parse(&input) else {
                let line = claude_permissions::control_response_line(
                    cli_id,
                    claude_questions::deny_response(
                        tool_use_id.as_deref(),
                        claude_permissions::ASK_IN_REPLY,
                    ),
                );
                claude_permissions::write_line(stdin, &line).await;
                return;
            };
            // The form waits for the user like an approval card: no timer answers it. Stop,
            // the end of the process or the CLI withdrawing the call close it.
            let card_id = format!("ask_{}", uuid::Uuid::now_v7().simple());
            let now = now_ms();
            let item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: claude_questions::card_kind(&card_id, questions),
            };
            self.permissions.insert(
                card_id,
                claude_permissions::PendingPermission {
                    thread_id: req.thread_id.clone(),
                    cli_request_id: cli_id.to_string(),
                    tool_name,
                    tool_use_id,
                    input,
                    suggestions: None,
                    stdin: Arc::clone(stdin),
                    question_item: Some(item.clone()),
                    approval_item: None,
                },
            );
            let _ = tx.send(ProviderEvent::RequestOpened {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                item,
            });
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
            kind: claude_permissions::approval_kind(&card_id, &request),
        };
        self.permissions.insert(
            card_id.clone(),
            claude_permissions::PendingPermission {
                thread_id: req.thread_id.clone(),
                cli_request_id: cli_id.to_string(),
                tool_name,
                tool_use_id,
                input,
                suggestions: request.get("permission_suggestions").cloned(),
                stdin: Arc::clone(stdin),
                question_item: None,
                approval_item: Some(item.clone()),
            },
        );
        let _ = tx.send(ProviderEvent::RequestOpened {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            item,
        });
    }

    /// Tool calls the turn's `result` lists as refused: their rows show it, and a refusal the
    /// user never saw a card for gets a notice saying why and what to change.
    fn mark_denials(
        &self,
        req: &TurnRequest,
        result: &Value,
        tool_items: &mut HashMap<String, TurnItem>,
        tx: &mpsc::UnboundedSender<ProviderEvent>,
    ) {
        let Some(denials) = result.get("permission_denials").and_then(Value::as_array) else {
            return;
        };
        for d in denials {
            let tool_use_id = d.get("tool_use_id").and_then(Value::as_str).unwrap_or("");
            let tool_name = d.get("tool_name").and_then(Value::as_str).unwrap_or("tool");
            if let Some(mut item) = tool_items.remove(tool_use_id) {
                let changed = match &mut item.kind {
                    TurnItemKind::FileChange { status, .. }
                    | TurnItemKind::DynamicTool { status, .. } => {
                        *status = "denied".into();
                        true
                    }
                    TurnItemKind::CommandExecution { exit_code, .. } => {
                        *exit_code = Some(1);
                        true
                    }
                    _ => false,
                };
                if changed {
                    item.updated_at_ms = now_ms();
                    let _ = tx.send(ProviderEvent::ItemUpserted(item));
                }
            }
            if !tool_use_id.is_empty() && self.permissions.was_asked(tool_use_id) {
                continue;
            }
            let input = d.get("tool_input").cloned().unwrap_or(json!({}));
            let now = now_ms();
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::SystemNotice {
                    level: "warning".into(),
                    message: claude_permissions::denial_notice(tool_name, &input),
                },
            }));
        }
    }
}

/// Cards (question forms and approvals) whose call ended unanswered (process gone, CLI withdrew
/// it) show as closed instead of waiting forever with buttons that do nothing.
fn close_question_cards(
    gone: Vec<claude_permissions::PendingPermission>,
    tx: &mpsc::UnboundedSender<ProviderEvent>,
) {
    close_question_items(gone.into_iter().filter_map(|p| p.card()), tx);
}

fn close_question_items(
    items: impl IntoIterator<Item = TurnItem>,
    tx: &mpsc::UnboundedSender<ProviderEvent>,
) {
    for mut item in items {
        if claude_permissions::expire_card(&mut item.kind) {
            item.updated_at_ms = now_ms();
            let _ = tx.send(ProviderEvent::ItemUpserted(item));
        }
    }
}

/// Warning row for an agent message dropped for its size ([`line_reader::MAX_LINE_BYTES`]).
fn oversized_line_notice(req: &TurnRequest, agent: &str) -> ProviderEvent {
    let now = now_ms();
    ProviderEvent::ItemUpserted(TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: req.thread_id.clone(),
        run_id: req.run_id.clone(),
        ordinal: 0,
        created_at_ms: now,
        updated_at_ms: now,
        kind: TurnItemKind::SystemNotice {
            level: "warning".into(),
            message: format!(
                "{agent} sent a message larger than {} MB. It was dropped, so this reply may be incomplete.",
                line_reader::MAX_LINE_BYTES / (1024 * 1024)
            ),
        },
    })
}

/// A turn that cannot resume its native session starts a fresh one: unless the caller already
/// gave a handoff context, the fresh session gets the thread's conversation.
fn with_lost_session_replay(req: &mut TurnRequest) {
    if req.handoff_context.is_none() {
        req.handoff_context = req
            .lost_session_replay
            .as_ref()
            .and_then(ReplayContext::build);
    }
}

/// `--model` of a Claude turn: the turn's model, else the instance default; `Default` and empty
/// mean none; aliases (`opus`) and display names (`Claude Opus 5.5`) become manifest slugs.
pub fn claude_turn_model(turn: Option<&str>, instance_default: Option<&str>) -> Option<String> {
    // A picker key `claude-augura|claude-opus-5-5` names the account and the model: keep the model.
    let pick = |m: Option<&str>| {
        m.map(|m| m.rsplit('|').next().unwrap_or(m).trim())
            .filter(|m| !m.is_empty() && *m != "Default")
            .map(String::from)
    };
    pick(turn)
        .or_else(|| pick(instance_default))
        .map(|m| model_catalog::canonical_claude_model(&m))
}

/// `CLAUDE_CONFIG_DIR=<path>` entry of a Claude instance's args, `~/` expanded.
pub fn claude_config_dir_from_args(args: &[String]) -> Option<PathBuf> {
    let raw = args
        .iter()
        .find_map(|a| a.strip_prefix("CLAUDE_CONFIG_DIR="))?
        .trim();
    if raw.is_empty() {
        return None;
    }
    Some(claude_session::expand_home(raw))
}

#[async_trait]
impl ProviderAdapter for ClaudeCliAdapter {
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
        "claude"
    }
    fn default_model(&self) -> Option<String> {
        self.default_model.clone()
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        // T3 model manifest (bundled, T3's local copy or refreshed), filtered by the installed CLI.
        let version = self.cli_version.lock().clone();
        model_catalog::claude_models(version.as_deref())
    }
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_resume_session: true,
            can_fork_natively: true,
            can_steer_mid_turn: true,
            can_stream_reasoning: true,
            can_inject_mcp: true,
            supported_runtime_modes: vec![
                RuntimeMode::Supervised,
                RuntimeMode::AutoAcceptEdits,
                RuntimeMode::Auto,
                RuntimeMode::FullAccess,
            ],
            has_native_plan_mode: true,
            supports_subagents: true,
            supports_background_compaction: true,
            can_rollback_conversation: true,
            reports_usage_limits: true,
            provider_enforced_policy: true,
        }
    }

    async fn health_check(&self) -> (bool, Option<String>) {
        match Command::new(exe(&self.binary))
            .arg("--version")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .await
        {
            Ok(out) if out.status.success() => {
                let v = String::from_utf8_lossy(&out.stdout).trim().to_string();
                if !v.is_empty() {
                    *self.cli_version.lock() = Some(v.clone());
                }
                (true, if v.is_empty() { None } else { Some(v) })
            }
            _ => (false, None),
        }
    }

    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        // T3: a session whose transcript is gone (cleaned up, or made under another account) is
        // not resumed: `claude --resume` would exit 1 on every message.
        let mut req = req;
        let resume = req
            .provider_session_id
            .clone()
            .filter(|sid| self.session_resumable(sid, &req.env) != Some(false));
        if resume.is_none() && req.provider_session_id.is_some() {
            tracing::warn!(
                thread_id = %req.thread_id,
                "claude session transcript missing, starting a fresh session"
            );
            with_lost_session_replay(&mut req);
        }
        let mut turn_started = false;
        let mut out = self
            .run_claude_once(&req, resume.as_deref(), &tx, &mut turn_started)
            .await?;
        if out.resume_missing {
            // Retried once without `--resume`, with the conversation replayed: the new session id
            // is bound by the retry.
            tracing::warn!(
                thread_id = %req.thread_id,
                "claude resume target not found, retrying without --resume"
            );
            with_lost_session_replay(&mut req);
            out = self
                .run_claude_once(&req, None, &tx, &mut turn_started)
                .await?;
        }

        if out.rate_limited {
            return Ok(());
        }
        if out.success {
            let _ = tx.send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            });
        } else {
            let config_root =
                claude_session::claude_config_root(&req.env, self.config_dir.as_deref());
            let default_root = std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".claude"));
            let model = claude_turn_model(req.model_id.as_deref(), self.default_model.as_deref());
            let failure = claude_session::classify_failure(&claude_session::FailureInput {
                exit_code: out.exit_code,
                result_error: out.result_error.as_deref(),
                stderr_tail: &out.stderr_tail,
                config_dir: config_root
                    .as_deref()
                    .filter(|r| Some(*r) != default_root.as_deref()),
                model: model.as_deref(),
            });
            tracing::warn!(
                thread_id = %req.thread_id,
                exit_code = ?out.exit_code,
                code = %failure.code,
                "claude turn failed: {}",
                failure.message
            );
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: failure.code,
                message: failure.message,
                detail: Some(failure.detail),
            });
        }
        Ok(())
    }

    async fn steer_turn(
        &self,
        thread_id: &str,
        _steer_id: &str,
        text: &str,
    ) -> Result<(), ProviderError> {
        let live = self
            .live
            .lock()
            .get(thread_id)
            .map(|l| (Arc::clone(&l.stdin), Arc::clone(&l.steers)));
        let Some((stdin, steers)) = live else {
            return Err(ProviderError::Unavailable("no running Claude turn".into()));
        };
        // Counted under the stdin lock: the turn's `result` closes stdin under the same lock, so
        // it sees every steer written before it.
        let mut guard = stdin.lock().await;
        let Some(w) = guard.as_mut() else {
            return Err(ProviderError::Unavailable(
                "the Claude turn already ended".into(),
            ));
        };
        let line = claude_permissions::user_message_line(text);
        let written = async {
            w.write_all(line.as_bytes()).await?;
            w.flush().await
        }
        .await;
        if let Err(e) = written {
            *guard = None;
            return Err(ProviderError::Io(e));
        }
        steers.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(())
    }

    async fn compact_session(
        &self,
        req: &CompactionRequest,
    ) -> Result<CompactionOutcome, ProviderError> {
        let mut cmd = Command::new(exe(&self.binary));
        for var in claude_session::INHERITED_ENV_REMOVED {
            cmd.env_remove(var);
        }
        if let Some(dir) = &self.config_dir {
            cmd.env("CLAUDE_CONFIG_DIR", dir);
        }
        cmd.envs(req.env.iter().cloned());
        cmd.current_dir(&req.cwd)
            .args(["-p", "--verbose", "--output-format", "stream-json"])
            .args(["--resume", req.provider_session_id.as_str()]);
        let model = claude_turn_model(req.model_id.as_deref(), self.default_model.as_deref());
        if let Some(m) = model.as_deref() {
            cmd.args(["--model", m]);
        }
        cmd.arg("/compact")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        let mut child = cmd
            .spawn()
            .map_err(|e| ProviderError::Unavailable(e.to_string()))?;
        let stderr_task = child
            .stderr
            .take()
            .map(|e| tokio::spawn(claude_session::read_stderr_tail(e)));
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing stdout".into()))?;
        let read = async {
            let mut reader = BufReader::new(stdout);
            let mut buf = Vec::new();
            let mut scan = claude_session::CompactScan::default();
            while let Ok(Some(line)) =
                line_reader::next_line_lossy(&mut reader, &mut buf, line_reader::MAX_LINE_BYTES)
                    .await
            {
                if let Ok(v) = serde_json::from_str::<Value>(&line)
                    && scan.observe(&v)
                {
                    break;
                }
            }
            scan
        };
        let scan = match tokio::time::timeout(COMPACT_TIMEOUT, read).await {
            Ok(scan) => scan,
            Err(_) => {
                let _ = child.kill().await;
                return Err(ProviderError::Unavailable(
                    "Claude Code did not finish compacting within 5 minutes".into(),
                ));
            }
        };
        let status = match tokio::time::timeout(CLAUDE_ERROR_EXIT_WAIT, child.wait()).await {
            Ok(s) => s.ok(),
            Err(_) => {
                let _ = child.kill().await;
                None
            }
        };
        let stderr_tail = bounded_stderr_tail(stderr_task).await;
        scan.outcome(
            &req.provider_session_id,
            status.and_then(|s| s.code()),
            &stderr_tail,
        )
    }

    fn session_resumable(&self, session_id: &str, env: &[(String, String)]) -> Option<bool> {
        let root = claude_session::claude_config_root(env, self.config_dir.as_deref())?;
        claude_session::session_transcript_exists(&root, session_id)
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
        let response = if p.question_item.is_some() {
            // A question form answered without answers by question: dismissed, or declined by a
            // message the user sent while it was open.
            let message = match text.as_deref().map(str::trim) {
                Some(t) if t == fondation_protocol::USER_INPUT_DISMISSED || t.is_empty() => {
                    claude_questions::DISMISSED_MESSAGE.to_string()
                }
                Some(t) => claude_questions::text_message(t),
                None => claude_questions::DISMISSED_MESSAGE.to_string(),
            };
            claude_questions::deny_response(p.tool_use_id.as_deref(), &message)
        } else {
            claude_permissions::permission_response(&p, approved, text.as_deref())
        };
        let line = claude_permissions::control_response_line(&p.cli_request_id, response);
        claude_permissions::write_line(&p.stdin, &line).await;
        Ok(())
    }

    async fn resolve_user_input(
        &self,
        thread_id: &str,
        request_id: &str,
        answers: &std::collections::BTreeMap<String, fondation_protocol::UserInputAnswer>,
        text: Option<String>,
    ) -> Result<(), ProviderError> {
        let is_form = self
            .permissions
            .peek(request_id, |p| p.question_item.is_some())
            .unwrap_or(false);
        if !is_form {
            return self
                .resolve_request(thread_id, request_id, true, text)
                .await;
        }
        let Some(p) = self.permissions.take(request_id) else {
            return Ok(());
        };
        let response =
            claude_questions::answer_response(&p.input, p.tool_use_id.as_deref(), answers);
        let line = claude_permissions::control_response_line(&p.cli_request_id, response);
        claude_permissions::write_line(&p.stdin, &line).await;
        Ok(())
    }

    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError> {
        // The pid stays registered until the process exits (end of `run_turn`), so a process that
        // ignores SIGTERM can still be force-stopped.
        let pid = { self.running_pids.lock().get(thread_id).copied() };
        if let Some(pid) = pid {
            let _ = Command::new("kill")
                .args(["-TERM", &pid.to_string()])
                .status()
                .await;
        }
        Ok(())
    }

    async fn force_stop(&self, thread_id: &str) -> Result<(), ProviderError> {
        let pid = { self.running_pids.lock().remove(thread_id) };
        if let Some(pid) = pid {
            let _ = Command::new("kill")
                .args(["-KILL", &pid.to_string()])
                .status()
                .await;
        }
        Ok(())
    }
}

// ── 3. Native Codex Adapter (`codex app-server` JSON-RPC 2.0 over stdio) ──

pub struct CodexAppServerAdapter {
    id: String,
    binary: PathBuf,
    running_pids: Arc<Mutex<HashMap<String, u32>>>,
    /// Stdin, Codex thread and turn of each running Fondation thread (approvals, Stop).
    live: Mutex<HashMap<String, CodexLive>>,
    /// Approval cards waiting for the user.
    approvals: codex_approvals::CodexApprovalRegistry,
    /// Catalog of the installed CLI (`codex debug models`, what `model/list` serves), read at the
    /// health check and kept 10 minutes. Empty until then: the manifest list stands in.
    catalog: Mutex<Option<(std::time::Instant, Vec<ModelDescriptor>)>>,
}

impl CodexAppServerAdapter {
    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("codex")),
            running_pids: Arc::new(Mutex::new(HashMap::new())),
            live: Mutex::new(HashMap::new()),
            approvals: Default::default(),
            catalog: Mutex::new(None),
        }
    }

    /// Reads `codex debug models` again when the cached catalog is missing or older than 10 minutes.
    async fn refresh_catalog(&self) {
        let fresh = self
            .catalog
            .lock()
            .as_ref()
            .is_some_and(|(at, _)| at.elapsed() < std::time::Duration::from_secs(600));
        if fresh {
            return;
        }
        let out = tokio::time::timeout(
            std::time::Duration::from_secs(15),
            Command::new(exe(&self.binary))
                .args(["debug", "models"])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .output(),
        )
        .await;
        if let Ok(Ok(out)) = out {
            let models = model_catalog::parse_codex_catalog(&String::from_utf8_lossy(&out.stdout));
            if !models.is_empty() {
                *self.catalog.lock() = Some((std::time::Instant::now(), models));
            }
        }
    }

    fn supported_efforts(&self, model: &str) -> Vec<String> {
        self.models()
            .into_iter()
            .find(|m| m.id == model)
            .map(|m| m.efforts)
            .unwrap_or_default()
    }

    /// Model to use when the server refuses `rejected`: the account's default, else its first
    /// other model. `None` when there is no other model to try.
    fn fallback_model(&self, rejected: &str) -> Option<String> {
        self.default_model().filter(|m| m != rejected).or_else(|| {
            self.models()
                .into_iter()
                .map(|m| m.id)
                .find(|m| m != rejected)
        })
    }

    /// One `codex app-server` process for `req` on `model`, until the turn ends or the process
    /// stops. Streams items to `tx`; `run_turn` sends the turn's end.
    async fn run_codex_once(
        &self,
        req: &mut TurnRequest,
        model: &str,
        tx: &mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<CodexRunEnd, ProviderError> {
        let efforts = self.supported_efforts(model);
        let mut child = Command::new(exe(&self.binary))
            .arg("app-server")
            .envs(req.env.iter().cloned())
            .current_dir(&req.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| ProviderError::Unavailable(format!("codex app-server: {e}")))?;
        // Drained in the background: an early exit shows its tail, a chatty Codex never blocks.
        let stderr_task = child
            .stderr
            .take()
            .map(|e| tokio::spawn(claude_session::read_stderr_tail(e)));

        // Pipes first: an early return must not leave a pid registered.
        let stdin: codex_approvals::SharedStdin = Arc::new(tokio::sync::Mutex::new(Some(
            child
                .stdin
                .take()
                .ok_or_else(|| ProviderError::Protocol("missing codex stdin".into()))?,
        )));
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing codex stdout".into()))?;
        if let Some(pid) = child.id() {
            self.running_pids.lock().insert(req.thread_id.clone(), pid);
        }
        // Approval answers (`resolve_request`) and Stop (`cancel_turn`) write to the same stdin.
        let cancelled = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let waiters: CodexWaiters = Default::default();
        self.live.lock().insert(
            req.thread_id.clone(),
            CodexLive {
                stdin: Arc::clone(&stdin),
                codex_thread: None,
                turn_id: None,
                cancelled: Arc::clone(&cancelled),
                waiters: Arc::clone(&waiters),
            },
        );

        let init = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "clientInfo": { "name": "fondation-ultra", "version": "0.1.0" } }
        });
        claude_permissions::write_line(&stdin, &format!("{init}\n")).await;

        // Same Fondation thread, same Codex thread: a turn resumes the Codex thread bound by the
        // previous one (`provider_session_id`), so Codex keeps its own memory of the thread. A
        // resume Codex refuses falls back to a fresh thread that gets the conversation replayed.
        let mut resuming = req
            .provider_session_id
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty());
        let start = codex_thread_open(req, model, resuming);
        claude_permissions::write_line(&stdin, &format!("{start}\n")).await;

        let mut reader = BufReader::new(stdout);
        let mut line_buf = Vec::new();
        let mut timeline = codex_items::CodexTimeline::new(
            &req.thread_id,
            &req.run_id,
            &req.cwd.display().to_string(),
        );
        let mut sent_turn = false;
        // The turn ended (`turn/completed`) or failed; a read that just stops did neither.
        let mut finished = false;
        let mut failure: Option<CodexFailure> = None;
        let mut usage = turn_usage::CodexUsageTracker::default();
        // Something reached the timeline: a retry would show it twice.
        let mut output = false;
        let mut skipped = 0usize;
        let mut skipped_shown = 0usize;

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
                let _ = tx.send(oversized_line_notice(req, "Codex"));
            }
            let Ok(v) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            // The answer to a request of `steer_turn` (string id): handed to its waiter.
            if v.get("method").is_none()
                && let Some(id) = v.get("id").and_then(Value::as_str)
                && let Some(waiter) = waiters.lock().remove(id)
            {
                let _ = waiter.send(v);
                continue;
            }
            // Turn ends and errors of another Codex thread (a sub-agent) or of another turn
            // never end this one.
            let (bound_thread, bound_turn) = self
                .live
                .lock()
                .get(&req.thread_id)
                .map(|l| (l.codex_thread.clone(), l.turn_id.clone()))
                .unwrap_or_default();
            if codex_foreign_event(&v, bound_thread.as_deref(), bound_turn.as_deref()) {
                tracing::debug!(thread_id = %req.thread_id, "codex_foreign_event_skipped");
                continue;
            }
            usage.observe(&v);
            if resuming && v.get("id") == Some(&json!(2)) && v.get("error").is_some() {
                tracing::warn!(thread_id = %req.thread_id, "codex thread not resumable, starting a fresh one with the conversation replayed");
                resuming = false;
                with_lost_session_replay(req);
                let start = codex_thread_open(req, model, false);
                claude_permissions::write_line(&stdin, &format!("{start}\n")).await;
                continue;
            }
            // A request of the app-server (it waits for the answer): approvals become cards,
            // anything else is answered at once so Codex never waits on it.
            if let (Some(method), Some(rpc_id)) =
                (v.get("method").and_then(Value::as_str), v.get("id"))
            {
                self.on_server_request(req, method, rpc_id, &v, &stdin, &timeline, &cancelled, tx)
                    .await;
                continue;
            }
            if let Some(f) = codex_turn_failure(&v) {
                failure = Some(f);
                finished = true;
                break;
            }
            if !sent_turn && v.get("id") == Some(&json!(2)) {
                let codex_tid = v
                    .pointer("/result/thread/id")
                    .and_then(Value::as_str)
                    .unwrap_or(&req.thread_id)
                    .to_string();
                if let Some(l) = self.live.lock().get_mut(&req.thread_id) {
                    l.codex_thread = Some(codex_tid.clone());
                }
                let _ = tx.send(ProviderEvent::SessionBound {
                    thread_id: req.thread_id.clone(),
                    session_id: codex_tid.clone(),
                });
                let mut turn = json!({
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "turn/start",
                    "params": {
                        "threadId": codex_tid,
                        "input": [{ "type": "text", "text": req.prompt_text() }]
                    }
                });
                if let Some(e) = codex_effort_for(req.model_options.as_ref(), &efforts) {
                    turn["params"]["effort"] = json!(e);
                }
                if let Some(tier) = codex_service_tier(req.model_options.as_ref()) {
                    turn["params"]["serviceTier"] = json!(tier);
                }
                // A dead agent fails the turn: the read below ends and `finished` stays false.
                claude_permissions::write_line(&stdin, &format!("{turn}\n")).await;
                sent_turn = true;
                continue;
            }
            // The turn id, for `turn/interrupt` on Stop.
            let turn_id = if v.get("id") == Some(&json!(3)) {
                v.pointer("/result/turn/id")
            } else if v.get("method").and_then(Value::as_str) == Some("turn/started") {
                v.pointer("/params/turn/id")
            } else {
                None
            };
            if let Some(t) = turn_id.and_then(Value::as_str) {
                let interrupt = {
                    let mut live = self.live.lock();
                    live.get_mut(&req.thread_id).and_then(|l| {
                        l.turn_id = Some(t.to_string());
                        // Stop pressed before the turn had an id: interrupt it now.
                        cancelled
                            .load(std::sync::atomic::Ordering::SeqCst)
                            .then(|| l.codex_thread.clone())
                            .flatten()
                    })
                };
                if let Some(ct) = interrupt {
                    claude_permissions::write_line(
                        &stdin,
                        &codex_approvals::interrupt_line(&ct, t),
                    )
                    .await;
                }
            }
            match v.get("method").and_then(Value::as_str) {
                Some("serverRequest/resolved") => {
                    if let Some(id) = v.pointer("/params/requestId") {
                        let gone = self.approvals.forget_rpc(&req.thread_id, id);
                        close_question_items(gone.into_iter().filter_map(|p| p.card()), tx);
                    }
                }
                Some("turn/completed") => {
                    if v.pointer("/params/turn/status").and_then(Value::as_str)
                        == Some("interrupted")
                    {
                        // Like a stopped Claude turn: a failure the orchestrator ignores once the
                        // run is cancelled, never a "completed" turn.
                        failure = Some(CodexFailure {
                            code: "interrupted".into(),
                            message: "Codex stopped the turn.".into(),
                            detail: None,
                        });
                    }
                    finished = true;
                    break;
                }
                _ => {}
            }
            for ev in timeline.observe(&v, now_ms()) {
                output = true;
                let _ = tx.send(ev);
            }
        }

        // Text streamed so far stays, closed, above any failure row; unfinished tools stop.
        for ev in timeline.finish(now_ms()) {
            let _ = tx.send(ev);
        }
        // Stdin closed first: Codex saves the thread and exits; killed only past the grace.
        // Exited on its own (crash, refused start): its code and last stderr lines say why.
        let exited = stop_child_gracefully(&mut child, &stdin).await;
        let stderr_tail = bounded_stderr_tail(stderr_task).await;
        self.running_pids.lock().remove(&req.thread_id);
        self.live.lock().remove(&req.thread_id);
        // Cards still open belong to a process that is gone: answers to them go nowhere.
        let gone = self.approvals.drain_thread(&req.thread_id);
        close_question_items(gone.into_iter().filter_map(|p| p.card()), tx);
        close_question_items(self.approvals.take_closed(&req.thread_id), tx);
        if let Some(usage) = usage.finish() {
            let _ = tx.send(ProviderEvent::TurnUsage {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                usage,
            });
        }
        // A Codex that stops before `turn/completed` (crash, closed pipe) failed the turn.
        if failure.is_none() && !finished {
            failure = Some(codex_exit_failure(
                exited.and_then(|s| s.code()),
                &stderr_tail,
            ));
        }
        Ok(CodexRunEnd { failure, output })
    }
}

#[async_trait]
impl ProviderAdapter for CodexAppServerAdapter {
    async fn refresh_models(&self) {
        // Mark the cached catalog stale (kept as the fallback if the CLI fails), then read it again.
        if let Some((at, _)) = self.catalog.lock().as_mut()
            && let Some(old) =
                std::time::Instant::now().checked_sub(std::time::Duration::from_secs(601))
        {
            *at = old;
        }
        self.refresh_catalog().await;
    }
    fn subscription_sharing(&self) -> Option<Option<String>> {
        let home = std::env::var_os("CODEX_HOME")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".codex")))?;
        codex_chatgpt_sharing(&std::fs::read_to_string(home.join("auth.json")).ok()?)
    }
    fn running_pid(&self, thread_id: &str) -> Option<u32> {
        self.running_pids.lock().get(thread_id).copied()
    }

    fn instance_id(&self) -> &str {
        &self.id
    }
    fn label(&self) -> &str {
        "OpenAI Codex"
    }
    fn driver_kind(&self) -> &str {
        "codex"
    }
    fn default_model(&self) -> Option<String> {
        // T3 manifest `providers.codex.defaults.chat` when the CLI offers it, else its first model.
        let models = self.models();
        model_catalog::default_model("codex")
            .filter(|d| models.iter().any(|m| &m.id == d))
            .or_else(|| models.first().map(|m| m.id.clone()))
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        if let Some((_, m)) = self.catalog.lock().as_ref() {
            return m.clone();
        }
        model_catalog::codex_manifest_models()
    }
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_resume_session: true,
            can_fork_natively: true,
            can_steer_mid_turn: true,
            can_stream_reasoning: true,
            can_inject_mcp: true,
            supported_runtime_modes: vec![
                RuntimeMode::Supervised,
                RuntimeMode::AutoAcceptEdits,
                RuntimeMode::Auto,
                RuntimeMode::FullAccess,
            ],
            has_native_plan_mode: true,
            supports_subagents: true,
            supports_background_compaction: true,
            can_rollback_conversation: true,
            reports_usage_limits: true,
            provider_enforced_policy: true,
        }
    }
    async fn health_check(&self) -> (bool, Option<String>) {
        match Command::new(exe(&self.binary))
            .arg("--version")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .await
        {
            Ok(out) if out.status.success() => {
                self.refresh_catalog().await;
                (
                    true,
                    Some(String::from_utf8_lossy(&out.stdout).trim().into()),
                )
            }
            _ => (false, None),
        }
    }

    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        // The account's catalog (`codex debug models`, cached 10 minutes) must be loaded before
        // the default is chosen: without it `default_model` falls back to the bundled manifest,
        // whose default a ChatGPT account may not offer (first Codex turn after a daemon restart
        // failed with "model is not supported", pilot 2026-12-15).
        self.refresh_catalog().await;
        let model = req
            .model_id
            .clone()
            .map(|m| m.rsplit('|').next().unwrap_or(&m).trim().to_string())
            .filter(|m| !m.is_empty() && m != "Default")
            .or_else(|| self.default_model())
            .unwrap_or_else(|| "gpt-6.3-astra".into());
        let _ = tx.send(ProviderEvent::TurnStarted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        });
        let mut req = req;
        let mut end = self.run_codex_once(&mut req, &model, &tx).await?;
        // The server refused the model (a ChatGPT account without it, a retired slug): the turn
        // runs again once on the account's default model, with a notice saying so, instead of
        // failing every message until the user finds the model menu.
        if !end.output
            && let Some(f) = &end.failure
            && codex_model_rejected(f)
            && let Some(fallback) = self.fallback_model(&model)
        {
            tracing::warn!(
                thread_id = %req.thread_id,
                model = %model,
                fallback = %fallback,
                "codex_model_rejected_fallback"
            );
            let now = now_ms();
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::SystemNotice {
                    level: "warning".into(),
                    message: codex_model_fallback_notice(&model, &fallback),
                },
            }));
            end = self.run_codex_once(&mut req, &fallback, &tx).await?;
        }
        if let Some(f) = end.failure {
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: f.code,
                message: f.message,
                detail: f.detail,
            });
            return Ok(());
        }
        let _ = tx.send(ProviderEvent::TurnCompleted {
            thread_id: req.thread_id,
            run_id: req.run_id,
        });
        Ok(())
    }

    async fn steer_turn(
        &self,
        thread_id: &str,
        steer_id: &str,
        text: &str,
    ) -> Result<(), ProviderError> {
        let Some(live) = self.live.lock().get(thread_id).cloned() else {
            return Err(ProviderError::Unavailable("no running Codex turn".into()));
        };
        if live.cancelled.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(ProviderError::Unavailable(
                "the Codex turn is stopping".into(),
            ));
        }
        let (Some(codex_thread), Some(turn_id)) = (live.codex_thread, live.turn_id) else {
            return Err(ProviderError::Unavailable(
                "the Codex turn has not started yet".into(),
            ));
        };
        let rpc_id = format!("steer-{steer_id}");
        let (answer_tx, answer_rx) = oneshot::channel();
        live.waiters.lock().insert(rpc_id.clone(), answer_tx);
        let line = codex_steer_request(&rpc_id, &codex_thread, &turn_id, steer_id, text);
        if let Err(e) = write_line_checked(&live.stdin, &format!("{line}\n")).await {
            live.waiters.lock().remove(&rpc_id);
            return Err(e);
        }
        let answer = match tokio::time::timeout(CODEX_STEER_WAIT, answer_rx).await {
            Ok(Ok(v)) => v,
            Ok(Err(_)) => {
                return Err(ProviderError::Unavailable(
                    "Codex ended the turn before taking the message".into(),
                ));
            }
            Err(_) => {
                live.waiters.lock().remove(&rpc_id);
                return Err(ProviderError::Unavailable(
                    "Codex did not answer the steered message".into(),
                ));
            }
        };
        if answer.get("error").is_some() {
            return Err(ProviderError::Protocol(rpc_error_text(&answer)));
        }
        // A steer that opened a new turn: Stop and the turn end follow that one.
        if let Some(new_turn) = answer.pointer("/result/turnId").and_then(Value::as_str)
            && let Some(l) = self.live.lock().get_mut(thread_id)
        {
            l.turn_id = Some(new_turn.to_string());
        }
        Ok(())
    }

    async fn compact_session(
        &self,
        req: &CompactionRequest,
    ) -> Result<CompactionOutcome, ProviderError> {
        let mut child = Command::new(exe(&self.binary))
            .arg("app-server")
            .envs(req.env.iter().cloned())
            .current_dir(&req.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| ProviderError::Unavailable(format!("codex app-server: {e}")))?;
        let stderr_task = child
            .stderr
            .take()
            .map(|e| tokio::spawn(claude_session::read_stderr_tail(e)));
        let stdin: claude_permissions::SharedStdin =
            Arc::new(tokio::sync::Mutex::new(child.stdin.take()));
        let Some(stdout) = child.stdout.take() else {
            return Err(ProviderError::Protocol("missing codex stdout".into()));
        };
        let thread = req.provider_session_id.clone();
        let exchange = async {
            for msg in [
                json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize",
                        "params": { "clientInfo": { "name": "fondation-ultra", "version": "0.1.0" } } }),
                json!({ "jsonrpc": "2.0", "id": 2, "method": "thread/resume",
                        "params": { "threadId": thread, "cwd": req.cwd.display().to_string(), "excludeTurns": true } }),
            ] {
                write_line_checked(&stdin, &format!("{msg}\n")).await?;
            }
            let mut reader = BufReader::new(stdout);
            let mut buf = Vec::new();
            let mut scan = codex_items::CodexCompactScan::new(&thread);
            while let Ok(Some(line)) =
                line_reader::next_line_lossy(&mut reader, &mut buf, line_reader::MAX_LINE_BYTES)
                    .await
            {
                let Ok(v) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                // Requests of the app-server: nothing to approve while compacting.
                if let (Some(method), Some(rpc_id)) =
                    (v.get("method").and_then(Value::as_str), v.get("id"))
                {
                    claude_permissions::write_line(
                        &stdin,
                        &codex_approvals::unsupported_answer_line(rpc_id, method),
                    )
                    .await;
                    continue;
                }
                match scan.observe(&v) {
                    codex_items::CompactStep::Continue => {}
                    codex_items::CompactStep::Send(msg) => {
                        write_line_checked(&stdin, &format!("{msg}\n")).await?;
                    }
                    codex_items::CompactStep::Done(r) => return r,
                }
            }
            scan.at_eof()
        };
        let out = match tokio::time::timeout(COMPACT_TIMEOUT, exchange).await {
            Ok(out) => out,
            Err(_) => Err(ProviderError::Unavailable(
                "Codex did not finish compacting within 5 minutes".into(),
            )),
        };
        let _ = stop_child_gracefully(&mut child, &stdin).await;
        let tail = bounded_stderr_tail(stderr_task).await;
        out.map_err(|e| match e {
            ProviderError::Unavailable(m) if !tail.trim().is_empty() => ProviderError::Unavailable(
                format!("{m}: {}", tail.trim().lines().last().unwrap_or("")),
            ),
            other => other,
        })
    }

    async fn resolve_request(
        &self,
        _thread_id: &str,
        request_id: &str,
        approved: bool,
        text: Option<String>,
    ) -> Result<(), ProviderError> {
        let Some(p) = self.approvals.take(request_id) else {
            return Ok(());
        };
        let decision = codex_approvals::CodexDecision::from_answer(approved, text.as_deref());
        let result = codex_approvals::decision_result(&p.method, &p.params, decision);
        claude_permissions::write_line(
            &p.stdin,
            &codex_approvals::response_line(&p.rpc_id, result),
        )
        .await;
        Ok(())
    }

    async fn resolve_user_input(
        &self,
        thread_id: &str,
        request_id: &str,
        answers: &std::collections::BTreeMap<String, fondation_protocol::UserInputAnswer>,
        text: Option<String>,
    ) -> Result<(), ProviderError> {
        let is_form = self
            .approvals
            .peek(request_id, |p| {
                p.method == codex_approvals::USER_INPUT_METHOD
            })
            .unwrap_or(false);
        if !is_form {
            return self
                .resolve_request(thread_id, request_id, true, text)
                .await;
        }
        let Some(p) = self.approvals.take(request_id) else {
            return Ok(());
        };
        claude_permissions::write_line(
            &p.stdin,
            &codex_approvals::response_line(&p.rpc_id, codex_approvals::user_input_result(answers)),
        )
        .await;
        Ok(())
    }

    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError> {
        // T3 Stop: open cards are answered `cancel` and the turn is interrupted, so Codex ends it
        // itself (`turn/completed`, status interrupted). A Codex that does not end it within
        // 5 seconds, or a turn without an id yet, gets SIGTERM. The pid stays registered until
        // the process exits (end of `run_turn`), so it can still be force-stopped.
        let live = self.live.lock().get(thread_id).cloned();
        let pid = { self.running_pids.lock().get(thread_id).copied() };
        let Some(live) = live else {
            if let Some(pid) = pid {
                let _ = Command::new("kill")
                    .args(["-TERM", &pid.to_string()])
                    .status()
                    .await;
            }
            return Ok(());
        };
        live.cancelled
            .store(true, std::sync::atomic::Ordering::SeqCst);
        let open = self.approvals.drain_thread(thread_id);
        self.approvals.park_closed(&open);
        for p in open {
            let result = codex_approvals::decision_result(
                &p.method,
                &p.params,
                codex_approvals::CodexDecision::Cancel,
            );
            claude_permissions::write_line(
                &p.stdin,
                &codex_approvals::response_line(&p.rpc_id, result),
            )
            .await;
        }
        let interrupted = match (&live.codex_thread, &live.turn_id) {
            (Some(ct), Some(t)) => {
                claude_permissions::write_line(
                    &live.stdin,
                    &codex_approvals::interrupt_line(ct, t),
                )
                .await;
                true
            }
            _ => false,
        };
        let Some(pid) = pid else {
            return Ok(());
        };
        let pids = Arc::clone(&self.running_pids);
        let tid = thread_id.to_string();
        let grace = if interrupted {
            CODEX_INTERRUPT_GRACE
        } else {
            std::time::Duration::ZERO
        };
        tokio::spawn(async move {
            tokio::time::sleep(grace).await;
            let still = pids.lock().get(&tid).copied() == Some(pid);
            if still {
                let _ = Command::new("kill")
                    .args(["-TERM", &pid.to_string()])
                    .status()
                    .await;
            }
        });
        Ok(())
    }

    async fn force_stop(&self, thread_id: &str) -> Result<(), ProviderError> {
        let open = self.approvals.drain_thread(thread_id);
        self.approvals.park_closed(&open);
        let pid = { self.running_pids.lock().remove(thread_id) };
        if let Some(pid) = pid {
            let _ = Command::new("kill")
                .args(["-KILL", &pid.to_string()])
                .status()
                .await;
        }
        Ok(())
    }
}

/// How long Stop waits for Codex to end an interrupted turn before SIGTERM.
const CODEX_INTERRUPT_GRACE: std::time::Duration = std::time::Duration::from_secs(5);

/// Answers awaited by requests sent on a live Codex connection (`turn/steer`), by string id.
type CodexWaiters = Arc<Mutex<HashMap<String, oneshot::Sender<Value>>>>;

/// Most time a native compaction (`compact_session`) may take.
const COMPACT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);

/// Writes `line` to a provider's stdin, failing when the process is gone.
async fn write_line_checked(
    stdin: &claude_permissions::SharedStdin,
    line: &str,
) -> Result<(), ProviderError> {
    let mut guard = stdin.lock().await;
    let Some(w) = guard.as_mut() else {
        return Err(ProviderError::Unavailable(
            "the provider process is gone".into(),
        ));
    };
    let written = async {
        w.write_all(line.as_bytes()).await?;
        w.flush().await
    }
    .await;
    if let Err(e) = written {
        *guard = None;
        return Err(ProviderError::Io(e));
    }
    Ok(())
}

/// Codex `turn/steer`: `text` joins the running turn `turn_id` of `codex_thread`.
pub fn codex_steer_request(
    rpc_id: &str,
    codex_thread: &str,
    turn_id: &str,
    steer_id: &str,
    text: &str,
) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": rpc_id,
        "method": "turn/steer",
        "params": {
            "threadId": codex_thread,
            "expectedTurnId": turn_id,
            "input": [{ "type": "text", "text": text }],
            "clientUserMessageId": steer_id,
        }
    })
}

/// How long `steer_turn` waits for Codex to accept a steered message.
const CODEX_STEER_WAIT: std::time::Duration = std::time::Duration::from_secs(15);

/// Live state of a running Codex turn, shared with approval answers, steer and Stop.
#[derive(Clone)]
struct CodexLive {
    stdin: codex_approvals::SharedStdin,
    codex_thread: Option<String>,
    turn_id: Option<String>,
    cancelled: Arc<std::sync::atomic::AtomicBool>,
    waiters: CodexWaiters,
}

/// `true` for a `turn/started`, `turn/completed` or `error` notification of another Codex
/// thread (a sub-agent's) or of another turn than the bound ones. Unknown ids never filter.
pub fn codex_foreign_event(v: &Value, thread: Option<&str>, turn: Option<&str>) -> bool {
    let method = v.get("method").and_then(Value::as_str);
    if !matches!(method, Some("turn/started" | "turn/completed" | "error")) {
        return false;
    }
    let p = v.get("params");
    let of_thread = p.and_then(|p| p.get("threadId")).and_then(Value::as_str);
    if let (Some(bound), Some(t)) = (thread, of_thread)
        && bound != t
    {
        return true;
    }
    // A new turn of the bound thread (after a steer) is ours: `turn/started` rebinds it.
    if method == Some("turn/started") {
        return false;
    }
    let of_turn = p
        .and_then(|p| p.pointer("/turn/id").or_else(|| p.get("turnId")))
        .and_then(Value::as_str);
    matches!((turn, of_turn), (Some(bound), Some(t)) if bound != t)
}

impl CodexAppServerAdapter {
    /// A JSON-RPC request of the app-server. Approvals open a card (answered by
    /// `resolve_request`, or `cancel` at once when Stop was already pressed); other requests get
    /// an immediate answer.
    #[allow(clippy::too_many_arguments)]
    async fn on_server_request(
        &self,
        req: &TurnRequest,
        method: &str,
        rpc_id: &Value,
        v: &Value,
        stdin: &codex_approvals::SharedStdin,
        timeline: &codex_items::CodexTimeline,
        cancelled: &std::sync::atomic::AtomicBool,
        tx: &mpsc::UnboundedSender<ProviderEvent>,
    ) {
        let params = v.get("params").cloned().unwrap_or(json!({}));
        if method == codex_approvals::USER_INPUT_METHOD
            && let Some(questions) = codex_approvals::user_input_questions(&params)
        {
            if cancelled.load(std::sync::atomic::Ordering::SeqCst) {
                let result = json!({ "answers": {} });
                claude_permissions::write_line(
                    stdin,
                    &codex_approvals::response_line(rpc_id, result),
                )
                .await;
                return;
            }
            let card_id = format!("ask_{}", uuid::Uuid::now_v7().simple());
            let now = now_ms();
            let item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now,
                updated_at_ms: now,
                kind: claude_questions::card_kind(&card_id, questions),
            };
            self.approvals.insert(
                card_id,
                codex_approvals::PendingCodexApproval {
                    thread_id: req.thread_id.clone(),
                    rpc_id: rpc_id.clone(),
                    method: method.to_string(),
                    params,
                    stdin: Arc::clone(stdin),
                    question_item: Some(item.clone()),
                    approval_item: None,
                },
            );
            let _ = tx.send(ProviderEvent::RequestOpened {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                item,
            });
            return;
        }
        if !codex_approvals::is_approval_method(method) {
            tracing::info!(thread_id = %req.thread_id, method, "codex_server_request_unsupported");
            claude_permissions::write_line(
                stdin,
                &codex_approvals::unsupported_answer_line(rpc_id, method),
            )
            .await;
            return;
        }
        if cancelled.load(std::sync::atomic::Ordering::SeqCst) {
            let result = codex_approvals::decision_result(
                method,
                &params,
                codex_approvals::CodexDecision::Cancel,
            );
            claude_permissions::write_line(stdin, &codex_approvals::response_line(rpc_id, result))
                .await;
            return;
        }
        let files = params
            .get("itemId")
            .and_then(Value::as_str)
            .map(|id| timeline.file_paths(id))
            .unwrap_or_default();
        let card_id = format!("apr_{}", uuid::Uuid::now_v7().simple());
        let kind = codex_approvals::approval_kind(&card_id, method, &params, &files);
        let now = now_ms();
        let item = TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now,
            updated_at_ms: now,
            kind,
        };
        self.approvals.insert(
            card_id,
            codex_approvals::PendingCodexApproval {
                thread_id: req.thread_id.clone(),
                rpc_id: rpc_id.clone(),
                method: method.to_string(),
                params,
                stdin: Arc::clone(stdin),
                question_item: None,
                approval_item: Some(item.clone()),
            },
        );
        let _ = tx.send(ProviderEvent::RequestOpened {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            item,
        });
    }

    /// Open approval cards of a thread (tests and diagnostics).
    pub fn open_approvals(&self, thread_id: &str) -> usize {
        self.approvals.open_count(thread_id)
    }
}

// ── 4. Strict Generic ACP Adapter (JSON-RPC 2.0 over stdio: Antigravity, OpenCode, Kiro, Pi, Gemini) ──

pub struct AcpStdioAdapter {
    id: String,
    label: String,
    command: String,
    args: Vec<String>,
    /// `FONDATION_CREDENTIAL_ENV=<NAME>` in the config args: the agent needs this key in the
    /// daemon environment before it can load models (T3 "Connect to load models").
    credential_env: Option<String>,
    /// `FONDATION_SETUP_FILE=<path>` in the config args: the agent is set up outside the app
    /// (its own login writes this file); until then T3 says "No in-app sign-in advertised".
    setup_file: Option<String>,
    running_pids: Mutex<HashMap<String, u32>>,
    /// Model list the agent publishes in `session/new` (T3 ACP registry probe), read at the health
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
struct ProbeState {
    failure: Option<&'static str>,
    listed_at: Option<u64>,
}

fn unix_now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Folders where provider CLIs are commonly installed, searched after `PATH`: a daemon started by
/// launchd has a minimal PATH, and a login-shell PATH can miss tool-specific folders.
pub fn common_bin_dirs() -> Vec<PathBuf> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_default();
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

fn is_executable(p: &Path) -> bool {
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
    let expanded = match cmd.strip_prefix("~/") {
        Some(rest) => std::env::var_os("HOME").map(|h| PathBuf::from(h).join(rest))?,
        None => PathBuf::from(cmd),
    };
    if expanded.components().count() > 1 || expanded.is_absolute() {
        return is_executable(&expanded).then_some(expanded);
    }
    let path_dirs: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).collect())
        .unwrap_or_default();
    path_dirs
        .into_iter()
        .chain(common_bin_dirs())
        .map(|d| d.join(cmd))
        .find(|p| is_executable(p))
}

/// What to spawn for `bin`: its resolved path, else the name as given (the spawn error then says
/// it is missing).
pub fn exe(bin: &Path) -> PathBuf {
    resolve_binary(&bin.to_string_lossy()).unwrap_or_else(|| bin.to_path_buf())
}

/// Binary and arguments an ACP driver kind runs when its config names no binary (T3 has native
/// `opencode`, `gemini`, `cursor`... drivers; Fondation runs them over ACP).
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
    /// T3 OpenCode `agent` descriptor: primary agents `build` (default) and `plan`, exposed by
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
    /// than 10 minutes (T3 re-probes on each provider refresh). One probe at a time.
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
        let outcome = acp_models::probe_outcome(&command, &args, &dir).await;
        let (found, failure) = match outcome {
            acp_models::ProbeOutcome::Session(c) => (c, None),
            acp_models::ProbeOutcome::SignIn => (None, Some("signin")),
            acp_models::ProbeOutcome::NoReply => (None, Some("unresponsive")),
        };
        {
            let mut st = probe_state.lock();
            st.failure = failure;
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
        // T3: the session's current model is the default of a published list.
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
            // T3: no `fastMode` descriptor for ACP agents, so the speed switch is hidden.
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
        tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let mut child = Command::new(exe(Path::new(&self.command)))
            .args(&self.args)
            .envs(req.env.iter().cloned())
            .current_dir(&req.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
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

        let _ = tx.send(ProviderEvent::TurnStarted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        });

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
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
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
            }));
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
        );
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
        match failure {
            None => {
                let _ = tx.send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                });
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
                let _ = tx.send(ProviderEvent::TurnFailed {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                    code,
                    message,
                    detail,
                });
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
            let _ = Command::new("kill")
                .args(["-TERM", &pid.to_string()])
                .status()
                .await;
        }
        Ok(())
    }

    async fn force_stop(&self, thread_id: &str) -> Result<(), ProviderError> {
        let pid = { self.running_pids.lock().remove(thread_id) };
        if let Some(pid) = pid {
            let _ = Command::new("kill")
                .args(["-KILL", &pid.to_string()])
                .status()
                .await;
        }
        Ok(())
    }
}

/// How a provider process ended its turn, for the single exit path of ACP turns.
enum AcpEnding {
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
fn rpc_error_text(v: &Value) -> String {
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
const CHILD_EXIT_GRACE: std::time::Duration = std::time::Duration::from_secs(3);

/// Ends a provider process: stdin closed first so it can save its session and exit, then a
/// bounded wait, then SIGKILL. Returns the exit status when it exited on its own.
async fn stop_child_gracefully(
    child: &mut tokio::process::Child,
    stdin: &claude_permissions::SharedStdin,
) -> Option<std::process::ExitStatus> {
    claude_permissions::close(stdin).await;
    match tokio::time::timeout(CHILD_EXIT_GRACE, child.wait()).await {
        Ok(status) => status.ok(),
        Err(_) => {
            let _ = child.kill().await;
            None
        }
    }
}

/// The stderr tail of a reader task, waiting at most 2 seconds (a grandchild may keep the pipe).
async fn bounded_stderr_tail(task: Option<tokio::task::JoinHandle<String>>) -> String {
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
async fn acp_write(stdin: &claude_permissions::SharedStdin, msg: &Value) -> bool {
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
        tx: &mpsc::UnboundedSender<ProviderEvent>,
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
                let _ = tx.send(oversized_line_notice(req, &label));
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
                    )));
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
                    let _ = tx.send(ProviderEvent::SessionBound {
                        thread_id: req.thread_id.clone(),
                        session_id: sid.clone(),
                    });
                    // The session's own list decides how the model is set (T3 applyModelSelection).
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
                        "prompt": [{ "type": "text", "text": req.prompt_text() }]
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
                    let _ = tx.send(ProviderEvent::TurnUsage {
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        usage,
                    });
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
                    let _ = tx.send(ProviderEvent::ExtensionStatus {
                        thread_id: req.thread_id.clone(),
                        key: acp_models::RETRY_STATUS_KEY.into(),
                        text: String::new(),
                    });
                }
                acp_models::append_answer_chunk(acc, chunk, std::mem::take(&mut text_break));
                let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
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
                }));
            } else if method == Some("session/update") {
                // Title, usage, config, commands, tool calls: the agent is alive even when it is
                // slow to answer (OpenCode reconnecting an MCP server, retrying its model).
                // A tool call or plan between two message chunks: the next text is a new paragraph.
                text_break |= !acc.is_empty() && acp_models::ends_text_segment(&v);
                if let Some(text) = acp_models::retry_status(&v, &label) {
                    retrying = true;
                    let _ = tx.send(ProviderEvent::ExtensionStatus {
                        thread_id: req.thread_id.clone(),
                        key: acp_models::RETRY_STATUS_KEY.into(),
                        text,
                    });
                }
                let _ = tx.send(ProviderEvent::AgentActivity {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                });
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
        tx: &mpsc::UnboundedSender<ProviderEvent>,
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
        let _ = tx.send(ProviderEvent::RequestOpened {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            item,
        });
    }

    /// Open permission cards of a thread (tests and diagnostics).
    pub fn open_approvals(&self, thread_id: &str) -> usize {
        self.permissions.open_count(thread_id)
    }
}

/// Curated ACP Registry entries (matching T3 Code's built-in ACP ecosystem).
pub fn default_acp_registry() -> Vec<ProviderInstanceConfig> {
    vec![
        ProviderInstanceConfig {
            instance_id: "opencode-acp".into(),
            label: "OpenCode (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("opencode".into()),
            args: vec!["acp".into()],
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        },
        ProviderInstanceConfig {
            instance_id: "gemini-acp".into(),
            label: "Gemini CLI (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("gemini".into()),
            args: vec!["--acp".into()],
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        },
        ProviderInstanceConfig {
            instance_id: "kiro-acp".into(),
            label: "Kiro (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("kiro-cli".into()),
            args: vec!["acp".into()],
            default_model: None,
            enabled: false,
            appearance: Default::default(),
        },
    ]
}

/// Dynamic registry routing strictly by `ProviderInstanceId` (never by driver kind).
#[derive(Default)]
pub struct ProviderRegistry {
    instances: RwLock<HashMap<String, Arc<dyn ProviderAdapter>>>,
    /// Saved display of each configured instance: label, color, badge, typography, config folder.
    display: RwLock<HashMap<String, InstanceDisplay>>,
}

#[derive(Debug, Clone, Default)]
struct InstanceDisplay {
    label: Option<String>,
    appearance: ProviderAppearance,
    config_dir: Option<String>,
    /// Driver kind of the saved config (`opencode` for a T3 native OpenCode instance, which
    /// Fondation runs over ACP like `opencode-acp`).
    config_driver: Option<String>,
}

impl ProviderRegistry {
    pub fn register(&self, adapter: Arc<dyn ProviderAdapter>) {
        self.instances
            .write()
            .insert(adapter.instance_id().to_string(), adapter);
    }

    pub fn register_from_config(&self, cfg: &ProviderInstanceConfig) {
        let config_dir = cfg
            .args
            .iter()
            .find_map(|a| a.strip_prefix("CLAUDE_CONFIG_DIR="))
            .map(|d| d.trim().to_string())
            .filter(|d| !d.is_empty());
        self.display.write().insert(
            cfg.instance_id.clone(),
            InstanceDisplay {
                label: Some(cfg.label.trim().to_string()).filter(|l| !l.is_empty()),
                appearance: cfg.appearance.normalized(),
                config_dir: if cfg.driver_kind == "claude" {
                    config_dir.or_else(|| Some("~/.claude".into()))
                } else {
                    None
                },
                config_driver: Some(cfg.driver_kind.clone()),
            },
        );
        let adapter: Arc<dyn ProviderAdapter> = match cfg.driver_kind.as_str() {
            "claude" => {
                let mut a = ClaudeCliAdapter::new(
                    cfg.instance_id.clone(),
                    cfg.binary_path.as_ref().map(PathBuf::from),
                )
                .with_config_dir_from_args(&cfg.args);
                if !cfg.label.trim().is_empty() {
                    a.label = cfg.label.trim().to_string();
                }
                if cfg.default_model.is_some() {
                    a.default_model = cfg.default_model.clone();
                }
                Arc::new(a)
            }
            "codex" => Arc::new(CodexAppServerAdapter::new(
                cfg.instance_id.clone(),
                cfg.binary_path.as_ref().map(PathBuf::from),
            )),
            "replay" => Arc::new(ReplayAdapter::new(cfg.instance_id.clone())),
            "replay-alt" => Arc::new(ReplayAdapter::new_alt(cfg.instance_id.clone())),
            kind => {
                // A config without a binary runs its driver's CLI (`opencode acp`), never a
                // binary called `acp`.
                // Driver "acp" : the registry entry of the same id (`opencode-acp` runs `opencode acp`),
                // so a config saved without its binary (display name edited) keeps working.
                let defaults = acp_defaults(kind).or_else(|| {
                    acp_defaults(cfg.instance_id.split('-').next().unwrap_or_default())
                });
                let binary = cfg
                    .binary_path
                    .clone()
                    .map(|b| b.trim().to_string())
                    .filter(|b| !b.is_empty())
                    .or_else(|| defaults.map(|(b, _)| b.to_string()))
                    .unwrap_or_else(|| kind.to_string());
                let mut args = cfg.args.clone();
                if cfg
                    .binary_path
                    .as_deref()
                    .is_none_or(|b| b.trim().is_empty())
                    && let Some((_, default_args)) = defaults
                    && !args.iter().any(|a| default_args.contains(&a.as_str()))
                {
                    args.extend(default_args.iter().map(|a| a.to_string()));
                }
                Arc::new(AcpStdioAdapter::new(
                    cfg.instance_id.clone(),
                    cfg.label.clone(),
                    binary,
                    args,
                ))
            }
        };
        self.register(adapter);
    }

    pub fn remove(&self, instance_id: &str) {
        self.instances.write().remove(instance_id);
        self.display.write().remove(instance_id);
    }

    pub fn get(&self, instance_id: &str) -> Option<Arc<dyn ProviderAdapter>> {
        self.instances.read().get(instance_id).cloned()
    }

    /// Ids of the providers the apps may show; hidden adapters and merged duplicates are left out.
    pub fn list_ids(&self) -> Vec<String> {
        let map = self.instances.read();
        let mut keys: Vec<_> = map
            .iter()
            .filter(|(_, a)| !a.hidden())
            .map(|(k, _)| k.clone())
            .collect();
        keys.sort();
        let merged = self.merged_duplicates(&map);
        keys.retain(|k| !merged.contains(k));
        keys
    }

    /// Instances listed as one with another: a config with a T3 native driver kind (`opencode`,
    /// `gemini`, `kiro`) runs the same CLI over ACP as the registry instance of that product
    /// (`opencode-acp`), so the list shows the ACP one only. The merged id still routes its turns.
    fn merged_duplicates(
        &self,
        map: &HashMap<String, Arc<dyn ProviderAdapter>>,
    ) -> HashSet<String> {
        let display = self.display.read();
        let native = |id: &str| {
            display
                .get(id)
                .and_then(|d| d.config_driver.as_deref())
                .is_some_and(|k| acp_defaults(k).is_some())
        };
        let acp_brands: HashSet<String> = map
            .iter()
            .filter(|(id, a)| !a.hidden() && a.driver_kind() == "acp" && !native(id))
            .filter_map(|(_, a)| a.brand())
            .collect();
        map.iter()
            .filter(|(id, a)| native(id) && a.brand().is_some_and(|b| acp_brands.contains(&b)))
            .map(|(id, _)| id.clone())
            .collect()
    }

    /// Lists every visible provider's models again, past caches, all at once (Settings "Refresh
    /// models", app start), then returns the statuses.
    pub async fn refresh_models(&self) -> Vec<ProviderInstanceStatus> {
        let adapters: Vec<Arc<dyn ProviderAdapter>> = {
            let map = self.instances.read();
            let merged = self.merged_duplicates(&map);
            map.iter()
                .filter(|(id, a)| !a.hidden() && !merged.contains(*id))
                .map(|(_, a)| a.clone())
                .collect()
        };
        let mut set = tokio::task::JoinSet::new();
        for a in adapters {
            set.spawn(async move { a.refresh_models().await });
        }
        while set.join_next().await.is_some() {}
        self.list_statuses().await
    }

    pub async fn list_statuses(&self) -> Vec<ProviderInstanceStatus> {
        let adapters: Vec<Arc<dyn ProviderAdapter>> = {
            let map = self.instances.read();
            let merged = self.merged_duplicates(&map);
            let mut keys: Vec<_> = map
                .keys()
                .filter(|k| !merged.contains(*k))
                .cloned()
                .collect();
            keys.sort();
            keys.into_iter()
                .filter_map(|k| map.get(&k).cloned())
                .filter(|a| !a.hidden())
                .collect()
        };
        let mut out = Vec::with_capacity(adapters.len());
        for a in adapters {
            let (available, version) = a.health_check().await;
            let sharing = a.subscription_sharing();
            let source = a.model_source();
            let display = self
                .display
                .read()
                .get(a.instance_id())
                .cloned()
                .unwrap_or_else(|| InstanceDisplay {
                    config_dir: (a.driver_kind() == "claude").then(|| "~/.claude".to_string()),
                    ..Default::default()
                });
            let label = display
                .label
                .clone()
                .unwrap_or_else(|| a.label().to_string());
            let badge_text = display
                .appearance
                .badge_label
                .clone()
                .unwrap_or_else(|| fondation_protocol::provider_initials(&label));
            out.push(ProviderInstanceStatus {
                instance_id: a.instance_id().to_string(),
                label,
                driver_kind: a.driver_kind().to_string(),
                available,
                version,
                default_model: a.default_model(),
                models: a.models(),
                capabilities: a.capabilities(),
                auth_required: a.auth_required(),
                subscription_sharing: sharing.is_some(),
                auth_email: sharing.flatten(),
                appearance: display.appearance,
                badge_text: Some(badge_text),
                config_dir: display.config_dir,
                brand: a.brand(),
                binary: a.binary(),
                model_source: source.as_ref().map(|(s, _)| s.clone()),
                models_refreshed_at: source.and_then(|(_, at)| at),
            });
        }
        out
    }
}

/// Codex `auth.json`: a ChatGPT login (`auth_mode: "chatgpt"`, or tokens without an API key) means
/// usage draws on the ChatGPT plan (T3 subscriptionSharing). The email comes from the id token claims.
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
        // T3 native OpenCode instance: no binary, driver `opencode`. It used to run `acp`.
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
            events_tx: mpsc::UnboundedSender<ProviderEvent>,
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
