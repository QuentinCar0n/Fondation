pub mod review_guide_replay;

/// 96x54 PNG (four colour bands) used by the replay agent's `/image` answer.
const REPLAY_CHART_PNG_B64: &str = "iVBORw0KGgoAAAANSUhEUgAAAGAAAAA2CAYAAAA4T5zSAAAAiklEQVR42u3RMQ0AIAwAsElADJJIOFCBLGShYBjg3dejChp93ayUJ0q1s0vlmKVCgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIECBAgAABAgQIEPD3ALJCYI2ax7N6AAAAAElFTkSuQmCC";

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_protocol::{
    TurnModelOptions,
    InteractionMode, ModelDescriptor, ProviderCapabilities, ProviderInstanceConfig,
    ProviderInstanceStatus, RuntimeMode, TodoEntry, TurnItem, TurnItemKind,
};
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use thiserror::Error;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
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
    pub handoff_context: Option<String>,
    /// Effort / Thinking chosen in the composer for this turn (T3 `modelSelection.options`).
    pub model_options: Option<TurnModelOptions>,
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
    },
    /// T3 Pi `extension_ui_request` `setStatus` (provider-pi adapter.ts): a status line an
    /// extension keeps on the provider session; an empty text removes the key.
    ExtensionStatus {
        thread_id: String,
        key: String,
        text: String,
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
    async fn steer_turn(
        &self,
        _thread_id: &str,
        _steer_id: &str,
        _text: &str,
    ) -> Result<(), ProviderError> {
        Ok(())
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
        !a.is_empty() && a.len() <= 64 && a.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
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
pub fn acp_set_mode_request(session_id: &str, opts: Option<&TurnModelOptions>, id: u64) -> Option<Value> {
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

pub struct ReplayAdapter {
    id: String,
    /// Second scripted agent for handoff tests (`replay-alt`, "Test Agent B"): another label, driver
    /// and model, so a thread can really change provider without a paid agent.
    alt: bool,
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
        Self { alt: true, ..Self::new(id) }
    }
}

/// [wave19] The replay agent's generic `select` descriptors; it records the chosen values.
fn replay_select_options() -> Vec<fondation_protocol::ModelSelectDescriptor> {
    use fondation_protocol::{ModelSelectChoice, ModelSelectDescriptor};
    let choice = |id: &str, label: &str| ModelSelectChoice { id: id.into(), label: label.into() };
    vec![
        ModelSelectDescriptor {
            id: "verbosity".into(),
            label: Some("Verbosity".into()),
            choices: vec![choice("low", "Low"), choice("medium", "Medium"), choice("high", "High")],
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
        let v = std::env::var("FONDATION_TEST_CHATGPT_SHARING").ok().filter(|v| !v.is_empty() && v != "0")?;
        Some(if v == "1" { None } else { Some(v) })
    }
    fn instance_id(&self) -> &str {
        &self.id
    }
    fn label(&self) -> &str {
        if self.alt { "Test Agent B" } else { "Replay (Deterministic)" }
    }
    fn driver_kind(&self) -> &str {
        if self.alt { "replay-alt" } else { "replay" }
    }
    fn default_model(&self) -> Option<String> {
        Some(if self.alt { "replay-alt-v1" } else { "replay-v1" }.into())
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        vec![ModelDescriptor {
            id: if self.alt { "replay-alt-v1" } else { "replay-v1" }.into(),
            label: if self.alt { "Test Agent B v1" } else { "Replay v1 (Local)" }.into(),
            context_window: 200_000,
            supports_reasoning: true,
            // The replay agent accepts every option and records it in its reasoning card.
            supports_fast_mode: true,
            agents: vec!["build".into(), "plan".into()],
            // [wave19] Generic `select` descriptors (T3 ThreadSettingsSheet "Options"): one with a label,
            // one without (the choice screen is then titled "Option", T3's fallback).
            options: replay_select_options(),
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

        // T3 review guide prompt: answer with a deterministic tour built from the checkout's diff.
        if review_guide_replay::is_review_guide_prompt(&req.text) {
            let (cwd, prompt) = (req.cwd.clone(), req.text.clone());
            let slow = review_guide_replay::prompt_preferences(&prompt).is_some_and(|p| p.contains("/slow"));
            tokio::time::sleep(std::time::Duration::from_millis(if slow { 20_000 } else { 1_500 })).await;
            let answer = tokio::task::spawn_blocking(move || review_guide_replay::replay_review_guide(&cwd, &prompt))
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
                        kind: TurnItemKind::AssistantMessage { text, streaming: false },
                    }));
                    let _ = tx.send(ProviderEvent::TurnCompleted { thread_id: req.thread_id, run_id: req.run_id });
                }
                Err(message) => {
                    let _ = tx.send(ProviderEvent::TurnFailed {
                        thread_id: req.thread_id,
                        run_id: req.run_id,
                        code: "replay_failure".into(),
                        message,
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
            });
            return Ok(());
        }
        // `/fail`: the turn fails with a provider error (row "Failed" + error line in the thread list).
        if lower.contains("/fail") {
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: "replay_failure".into(),
                message: "Replay agent: simulated provider failure (rate limited)".into(),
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
                let _ = keep.send(ProviderEvent::UsageLimited { thread_id, run_id, reset_at_ms });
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
            let Some(rest) = line.trim().strip_prefix("/pistatus") else { continue };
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
                            let total: usize = if lower.contains("/approve long1") { 100_001 } else { 100_250 };
                            let head = "echo START ";
                            let tail = " END-OF-COMMAND";
                            format!("{head}{}{tail}", "x".repeat(total - head.len() - tail.len()))
                        } else {
                            "git push origin main".into()
                        }),
                        hook_digest: Some("b3a1f90c7d2e4411".into()),
                        subagent_name: None,
                        decision: None,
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
                    kind: if lower.contains("/question multi") {
                        // Question à choix multiples (T3 "Select all that apply").
                        TurnItemKind::UserInputRequest {
                            request_id: req_id,
                            prompt: "Quelles plateformes livrer dans cette version ?".into(),
                            options: vec!["iOS".into(), "macOS".into(), "Web".into()],
                            answer: None,
                            answer_attachments: vec![],
                            multi_select: true,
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
                    text: format!("Choix enregistré : **{ans}**."),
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
                    title: Some(if side_chat { "Side chat".into() } else { "Investigate flaky test".into() }),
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
            let _ = tx.send(ProviderEvent::TurnCompleted { thread_id: req.thread_id, run_id: req.run_id });
            return Ok(());
        }

        // `/mcpsignin <server>`: an MCP server of the turn needs a sign-in (T3 system notice with
        // `mcpSignIn`, row "<server> needs a sign-in" that opens the sign-in sheet). Message format of the
        // clients: "<server>\n<summary>".
        if lower.contains("/mcpsignin") {
            let server = req.text.split_whitespace().skip_while(|w| !w.to_lowercase().starts_with("/mcpsignin")).nth(1).unwrap_or("docs").to_string();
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
                    url: lower.contains("/linkrequest url").then(|| "https://build-box.tailnet.ts.net".into()),
                },
            }));
        }

        // `/mcpapp`: an MCP tool call that returns an app document (T3 `McpAppWebView`): the app can ask
        // for full screen or close itself ("The <server> app was closed" + "Show app").
        if lower.contains("/mcpapp") {
            let html = "<!doctype html><html><body style='margin:0;font-family:-apple-system;background:#171715;color:#ECEBE8'>\
<div style='padding:12px'><strong>Build times</strong><p>main 4m 12s · feature 3m 58s</p>\
<button id='fs' onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:2,method:'ui/request-display-mode',params:{mode:'fullscreen'}},'*')\">Full screen</button> \
<button id='close' onclick=\"window.parent.postMessage({jsonrpc:'2.0',method:'ui/notifications/request-teardown',params:{}},'*')\">Close app</button>\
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
            let entry = |turn: u32, t: &str, tool: Option<&str>, outcome: Option<&str>, ms: Option<u64>, len: Option<u32>, text: Option<&str>| {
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
                            entry(1, "tool", Some("file_search"), Some("ok"), Some(1200), None, None),
                            entry(2, "agent", None, None, None, Some(35), Some("Found it in target/ and in config/.")),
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
            let member = |title: &str, status: &str, progress: Option<&str>| fondation_protocol::WorkflowMember {
                id: format!("wfm_{}", uuid::Uuid::now_v7().simple()),
                title: title.into(),
                status: status.into(),
                progress: progress.map(String::from),
                child_thread_id: Some(format!("thr_{}", uuid::Uuid::now_v7().simple())),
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
                        description: Some("Collect the merged changes, then write the notes.".into()),
                        agents: Some("3 agents".into()),
                        phases: vec![
                            fondation_protocol::WorkflowPhase {
                                title: "Research".into(),
                                members: vec![
                                    member("Scan merged PRs", "completed", Some("Found 12 merged pull requests")),
                                    member("Read changelog", "running", Some("Reading CHANGELOG.md")),
                                ],
                            },
                            fondation_protocol::WorkflowPhase {
                                title: "Write".into(),
                                members: vec![member("Draft notes", "pending", None)],
                            },
                            // A phase whose agents have not started yet (T3 "No agents yet").
                            fondation_protocol::WorkflowPhase { title: "Publish".into(), members: vec![] },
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
                        TodoEntry { title: "Compiler le workspace Rust".into(), status: "done".into() },
                        TodoEntry { title: "Connecter le flux WebSocket temps réel".into(), status: "done".into() },
                        TodoEntry { title: "Valider macOS & iOS Simulator".into(), status: "in_progress".into() },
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
                command: if big_output { "cargo build -vv".into() } else { "cargo test -p fondation-protocol".into() },
                cwd: Some(req.cwd.display().to_string()),
                exit_code: Some(if tool_fails { 101 } else { 0 }),
                duration_ms: Some(12),
            },
        }));
        let data: Vec<u8> = if tool_fails {
            b"running 2 tests\ntest tests::wire_frame_roundtrip_and_compression ... FAILED\ntest result: FAILED. 1 passed; 1 failed\nerror: test failed, to rerun pass `-p fondation-protocol --lib`\n".to_vec()
        } else if big_output {
            (0..24_000).map(|i| format!("   Compiling crate-{i:05} v0.1.0 (verbose build line padding)\n")).collect::<String>().into_bytes()
        } else {
            b"running 2 tests\ntest tests::capability_clamp_never_emulates_unsupported_mode ... ok\ntest tests::wire_frame_roundtrip_and_compression ... ok\ntest result: ok. 2 passed; 0 failed\n".to_vec()
        };
        let _ = tx.send(ProviderEvent::CommandOutput { command_id: cmd_id, data });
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
            .and_then(|raw| serde_json::from_str::<std::collections::HashMap<String, String>>(&raw).ok())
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
            updated_at_ms: if stream_chars.is_some() { now_ms().max(now + 4) } else { now + 4 },
            kind: TurnItemKind::AssistantMessage {
                text: reply,
                streaming: false,
            },
        }));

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

pub struct ClaudeCliAdapter {
    id: String,
    label: String,
    binary: PathBuf,
    default_model: Option<String>,
    running_pids: Mutex<HashMap<String, u32>>,
    /// T3 "Claude accounts": a CLAUDE_CONFIG_DIR folder already signed in on this machine.
    config_dir: Option<PathBuf>,
}

impl ClaudeCliAdapter {
    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            label: "Claude Code".into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("claude")),
            default_model: Some("claude-sonnet-4-6".into()),
            running_pids: Mutex::new(HashMap::new()),
            config_dir: None,
        }
    }

    /// Reads `CLAUDE_CONFIG_DIR=<path>` from the instance args (`~` expands to $HOME).
    pub fn with_config_dir_from_args(mut self, args: &[String]) -> Self {
        self.config_dir = claude_config_dir_from_args(args);
        self
    }
}

/// `CLAUDE_CONFIG_DIR=<path>` entry of a Claude instance's args, `~/` expanded.
pub fn claude_config_dir_from_args(args: &[String]) -> Option<PathBuf> {
    let raw = args.iter().find_map(|a| a.strip_prefix("CLAUDE_CONFIG_DIR="))?.trim();
    if raw.is_empty() {
        return None;
    }
    if let Some(rest) = raw.strip_prefix("~/") {
        if let Some(home) = std::env::var_os("HOME") {
            return Some(PathBuf::from(home).join(rest));
        }
    }
    Some(PathBuf::from(raw))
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
        vec![
            ModelDescriptor {
                id: "claude-opus-4-6".into(),
                label: "Claude Opus 4.6".into(),
                context_window: 1_000_000,
                supports_reasoning: true,
                supports_fast_mode: claude_model_supports_fast_mode("claude-opus-4-6"),
                agents: vec![],
                options: vec![],
            },
            ModelDescriptor {
                id: "claude-sonnet-4-6".into(),
                label: "Claude Sonnet 4.6".into(),
                context_window: 1_000_000,
                supports_reasoning: true,
                supports_fast_mode: claude_model_supports_fast_mode("claude-sonnet-4-6"),
                agents: vec![],
                options: vec![],
            },
            ModelDescriptor {
                id: "claude-haiku-4-5".into(),
                label: "Claude Haiku 4.5".into(),
                context_window: 200_000,
                supports_reasoning: true,
                supports_fast_mode: claude_model_supports_fast_mode("claude-haiku-4-5"),
                agents: vec![],
                options: vec![],
            },
        ]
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
        match Command::new(&self.binary)
            .arg("--version")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .await
        {
            Ok(out) if out.status.success() => {
                let v = String::from_utf8_lossy(&out.stdout).trim().to_string();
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
        let mut cmd = Command::new(&self.binary);
        if let Some(dir) = &self.config_dir {
            cmd.env("CLAUDE_CONFIG_DIR", dir);
        }
        cmd.current_dir(&req.cwd)
            .args(["-p", "--verbose", "--output-format", "stream-json"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        if let Some(sid) = req.provider_session_id.as_deref() {
            cmd.args(["--resume", sid]);
        }

        if let Some(m) = req.model_id.as_deref().filter(|m| *m != "Default") {
            cmd.args(["--model", m]);
        }
        cmd.args(claude_option_args(req.model_options.as_ref()));

        match req.runtime_mode {
            RuntimeMode::FullAccess => {
                cmd.arg("--dangerously-skip-permissions");
            }
            RuntimeMode::AutoAcceptEdits => {
                cmd.args(["--permission-mode", "acceptEdits"]);
            }
            RuntimeMode::Supervised | RuntimeMode::Auto => {}
        }
        if req.interaction_mode == InteractionMode::Plan {
            cmd.args(["--permission-mode", "plan"]);
        }

        let prompt = match &req.handoff_context {
            Some(h) => format!("{h}\n\n{}", req.text),
            None => req.text.clone(),
        };
        cmd.arg(prompt);

        let mut child = cmd
            .spawn()
            .map_err(|e| ProviderError::Unavailable(e.to_string()))?;
        if let Some(pid) = child.id() {
            self.running_pids.lock().insert(req.thread_id.clone(), pid);
        }

        let _ = tx.send(ProviderEvent::TurnStarted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        });

        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing stdout".into()))?;
        let mut lines = BufReader::new(stdout).lines();
        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let mut accumulated = String::new();
        let mut rate_limited = false;

        while let Ok(Some(line)) = lines.next_line().await {
            if line.trim().is_empty() {
                continue;
            }
            if let Ok(val) = serde_json::from_str::<Value>(&line) {
                if let Some(sid) = val.get("session_id").and_then(Value::as_str) {
                    let _ = tx.send(ProviderEvent::SessionBound {
                        thread_id: req.thread_id.clone(),
                        session_id: sid.to_string(),
                    });
                }

                let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
                match kind {
                    "assistant" => {
                        if let Some(blocks) =
                            val.pointer("/message/content").and_then(Value::as_array)
                        {
                            for b in blocks {
                                match b.get("type").and_then(Value::as_str) {
                                    Some("thinking") => {
                                        if let Some(thinking) =
                                            b.get("thinking").and_then(Value::as_str)
                                        {
                                            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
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
                                            accumulated.push_str(t);
                                            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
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
                                        let tool_name = b
                                            .get("name")
                                            .and_then(Value::as_str)
                                            .unwrap_or("tool");
                                        let tool_id = b
                                            .get("id")
                                            .and_then(Value::as_str)
                                            .unwrap_or("cmd")
                                            .to_string();
                                        let input = b.get("input").cloned().unwrap_or(json!({}));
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
                                                TurnItemKind::FileChange {
                                                    path: input
                                                        .get("file_path")
                                                        .and_then(Value::as_str)
                                                        .unwrap_or("file")
                                                        .to_string(),
                                                    added: 0,
                                                    removed: 0,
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
                                        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                                            thread_id: req.thread_id.clone(),
                                            run_id: req.run_id.clone(),
                                            ordinal: 0,
                                            created_at_ms: now_ms(),
                                            updated_at_ms: now_ms(),
                                            kind: item_kind,
                                        }));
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
                                if b.get("type").and_then(Value::as_str) == Some("tool_result") {
                                    if let (Some(cid), Some(content)) = (
                                        b.get("tool_use_id").and_then(Value::as_str),
                                        b.get("content").and_then(Value::as_str),
                                    ) {
                                        let _ = tx.send(ProviderEvent::CommandOutput {
                                            command_id: cid.to_string(),
                                            data: content.as_bytes().to_vec(),
                                        });
                                    }
                                }
                            }
                        }
                    }
                    "result" => {
                        if val.get("is_error").and_then(Value::as_bool) == Some(true) {
                            let err_msg = val
                                .get("result")
                                .and_then(Value::as_str)
                                .unwrap_or("Claude error");
                            if err_msg.to_lowercase().contains("rate limit")
                                || err_msg.to_lowercase().contains("usage limit")
                            {
                                rate_limited = true;
                                let _ = tx.send(ProviderEvent::UsageLimited {
                                    thread_id: req.thread_id.clone(),
                                    run_id: req.run_id.clone(),
                                    reset_at_ms: now_ms() + 300_000,
                                });
                            }
                        } else if let Some(res) = val.get("result").and_then(Value::as_str) {
                            if accumulated.is_empty() {
                                accumulated = res.to_string();
                            }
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
                    _ => {}
                }
            }
        }

        let status = child.wait().await?;
        self.running_pids.lock().remove(&req.thread_id);

        if rate_limited {
            return Ok(());
        }
        if status.success() {
            let _ = tx.send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            });
        } else {
            let _ = tx.send(ProviderEvent::TurnFailed {
                thread_id: req.thread_id,
                run_id: req.run_id,
                code: format!("exit_{}", status.code().unwrap_or(-1)),
                message: "Claude CLI exited with non-zero status".into(),
            });
        }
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
    running_pids: Mutex<HashMap<String, u32>>,
}

impl CodexAppServerAdapter {
    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("codex")),
            running_pids: Mutex::new(HashMap::new()),
        }
    }
}

#[async_trait]
impl ProviderAdapter for CodexAppServerAdapter {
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
        Some("gpt-5.3-codex".into())
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        vec![
            ModelDescriptor {
                id: "gpt-5.3-codex".into(),
                label: "GPT-5.3 Codex".into(),
                context_window: 400_000,
                supports_reasoning: true,
                // T3 Codex `serviceTier` select (Standard / Fast).
                supports_fast_mode: true,
                agents: vec![],
                options: vec![],
            },
            ModelDescriptor {
                id: "gpt-5.4".into(),
                label: "GPT-5.4".into(),
                context_window: 400_000,
                supports_reasoning: true,
                // T3 Codex `serviceTier` select (Standard / Fast).
                supports_fast_mode: true,
                agents: vec![],
                options: vec![],
            },
        ]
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
        match Command::new(&self.binary)
            .arg("--version")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .await
        {
            Ok(out) if out.status.success() => {
                (true, Some(String::from_utf8_lossy(&out.stdout).trim().into()))
            }
            _ => (false, None),
        }
    }

    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let mut child = Command::new(&self.binary)
            .arg("app-server")
            .current_dir(&req.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| ProviderError::Unavailable(format!("codex app-server: {e}")))?;

        if let Some(pid) = child.id() {
            self.running_pids.lock().insert(req.thread_id.clone(), pid);
        }
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing codex stdin".into()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing codex stdout".into()))?;

        let init = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "clientInfo": { "name": "fondation-ultra", "version": "0.1.0" } }
        });
        stdin.write_all(format!("{init}\n").as_bytes()).await?;

        let start = json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "thread/start",
            "params": {
                "cwd": req.cwd.display().to_string(),
                "model": req.model_id.unwrap_or_else(|| "gpt-5.3-codex".into()),
                "approvalPolicy": match req.runtime_mode {
                    RuntimeMode::FullAccess => "never",
                    RuntimeMode::Auto | RuntimeMode::AutoAcceptEdits => "on-request",
                    RuntimeMode::Supervised => "untrusted",
                }
            }
        });
        stdin.write_all(format!("{start}\n").as_bytes()).await?;
        stdin.flush().await?;

        let _ = tx.send(ProviderEvent::TurnStarted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        });

        let mut reader = BufReader::new(stdout).lines();
        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let mut acc = String::new();
        let mut sent_turn = false;

        while let Ok(Some(line)) = reader.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line) {
                if !sent_turn && v.get("id") == Some(&json!(2)) {
                    let codex_tid = v
                        .pointer("/result/thread/id")
                        .and_then(Value::as_str)
                        .unwrap_or(&req.thread_id)
                        .to_string();
                    let _ = tx.send(ProviderEvent::SessionBound {
                        thread_id: req.thread_id.clone(),
                        session_id: codex_tid.clone(),
                    });
                    let turn = json!({
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "turn/start",
                        "params": {
                            "threadId": codex_tid,
                            "input": [{ "type": "text", "text": req.text }]
                        }
                    });
                    let mut turn = turn;
                    if let Some(e) = codex_effort(req.model_options.as_ref()) {
                        turn["params"]["effort"] = json!(e);
                    }
                    if let Some(tier) = codex_service_tier(req.model_options.as_ref()) {
                        turn["params"]["serviceTier"] = json!(tier);
                    }
                    let _ = stdin.write_all(format!("{turn}\n").as_bytes()).await;
                    let _ = stdin.flush().await;
                    sent_turn = true;
                }
                match v.get("method").and_then(Value::as_str) {
                    Some("item/agentMessage/delta") => {
                        if let Some(delta) = v.pointer("/params/delta").and_then(Value::as_str) {
                            acc.push_str(delta);
                            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                                id: msg_id.clone(),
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
                        }
                    }
                    Some("turn/completed") => {
                        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                            id: msg_id.clone(),
                            thread_id: req.thread_id.clone(),
                            run_id: req.run_id.clone(),
                            ordinal: 0,
                            created_at_ms: now_ms(),
                            updated_at_ms: now_ms(),
                            kind: TurnItemKind::AssistantMessage {
                                text: acc.clone(),
                                streaming: false,
                            },
                        }));
                        break;
                    }
                    _ => {}
                }
            }
        }

        let _ = child.kill().await;
        self.running_pids.lock().remove(&req.thread_id);
        let _ = tx.send(ProviderEvent::TurnCompleted {
            thread_id: req.thread_id,
            run_id: req.run_id,
        });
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
        let take = |key: &str| args.iter().find_map(|a| a.strip_prefix(key)).map(str::to_string).filter(|v| !v.is_empty());
        let credential_env = take("FONDATION_CREDENTIAL_ENV=");
        let setup_file = take("FONDATION_SETUP_FILE=");
        let args = args
            .into_iter()
            .filter(|a| !a.starts_with("FONDATION_CREDENTIAL_ENV=") && !a.starts_with("FONDATION_SETUP_FILE="))
            .collect();
        Self {
            id: id.into(),
            label: label.into(),
            command: command.into(),
            args,
            credential_env,
            setup_file,
            running_pids: Mutex::new(HashMap::new()),
        }
    }

    /// What is still missing before the agent can list models, if anything.
    pub fn missing_auth(&self) -> Option<&'static str> {
        if let Some(name) = &self.credential_env {
            if std::env::var(name).map(|v| v.trim().is_empty()).unwrap_or(true) {
                return Some("credentials");
            }
        }
        if let Some(path) = &self.setup_file {
            if !std::path::Path::new(path).exists() {
                return Some("external");
            }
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
    fn default_model(&self) -> Option<String> {
        None
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        if self.missing_auth().is_some() {
            return vec![];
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
        let ok = Command::new("which")
            .arg(&self.command)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await
            .map(|s| s.success())
            .unwrap_or(false);
        (ok, if ok { Some("acp-v1".into()) } else { None })
    }
    fn auth_required(&self) -> Option<String> {
        self.missing_auth().map(str::to_string)
    }
    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let mut child = Command::new(&self.command)
            .args(&self.args)
            .current_dir(&req.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| ProviderError::Unavailable(e.to_string()))?;

        if let Some(pid) = child.id() {
            self.running_pids.lock().insert(req.thread_id.clone(), pid);
        }
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing acp stdin".into()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing acp stdout".into()))?;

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
        stdin.write_all(format!("{init}\n").as_bytes()).await?;
        stdin.flush().await?;

        let _ = tx.send(ProviderEvent::TurnStarted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        });

        let mut reader = BufReader::new(stdout).lines();
        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let mut acc = String::new();
        let mut acp_session: Option<String> = None;

        while let Ok(Some(line)) = reader.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line) {
                if v.get("id") == Some(&json!(1)) {
                    let new_sess = json!({
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "session/new",
                        "params": { "cwd": req.cwd.display().to_string(), "mcpServers": [] }
                    });
                    let _ = stdin.write_all(format!("{new_sess}\n").as_bytes()).await;
                    let _ = stdin.flush().await;
                } else if v.get("id") == Some(&json!(2))
                    && acp_session.is_none()
                    && acp_set_mode_request("", req.model_options.as_ref(), 4).is_some()
                {
                    // T3 OpenCode agent: switch the session mode first, prompt on the reply (id 4).
                    let sid = v
                        .pointer("/result/sessionId")
                        .and_then(Value::as_str)
                        .unwrap_or("s1")
                        .to_string();
                    if let Some(set_mode) = acp_set_mode_request(&sid, req.model_options.as_ref(), 4) {
                        let _ = stdin.write_all(format!("{set_mode}\n").as_bytes()).await;
                        let _ = stdin.flush().await;
                    }
                    acp_session = Some(sid);
                } else if v.get("id") == Some(&json!(2)) || v.get("id") == Some(&json!(4)) {
                    let sid = acp_session.clone().unwrap_or_else(|| {
                        v.pointer("/result/sessionId")
                            .and_then(Value::as_str)
                            .unwrap_or("s1")
                            .to_string()
                    });
                    let prompt = json!({
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "session/prompt",
                        "params": {
                            "sessionId": sid,
                            "prompt": [{ "type": "text", "text": req.text }]
                        }
                    });
                    let _ = stdin.write_all(format!("{prompt}\n").as_bytes()).await;
                    let _ = stdin.flush().await;
                } else if v.get("id") == Some(&json!(3)) {
                    break;
                } else if v.get("method").and_then(Value::as_str) == Some("session/update") {
                    if let Some(chunk) = v
                        .pointer("/params/update/content/text")
                        .and_then(Value::as_str)
                    {
                        acc.push_str(chunk);
                        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                            id: msg_id.clone(),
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
                    }
                }
            }
        }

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

        let _ = child.kill().await;
        self.running_pids.lock().remove(&req.thread_id);
        let _ = tx.send(ProviderEvent::TurnCompleted {
            thread_id: req.thread_id,
            run_id: req.run_id,
        });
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
        },
        ProviderInstanceConfig {
            instance_id: "gemini-acp".into(),
            label: "Gemini CLI (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("gemini".into()),
            args: vec!["--experimental-acp".into()],
            default_model: None,
            enabled: true,
        },
        ProviderInstanceConfig {
            instance_id: "kiro-acp".into(),
            label: "Kiro (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("kiro-cli".into()),
            args: vec!["acp".into()],
            default_model: None,
            enabled: false,
        },
    ]
}

/// Dynamic registry routing strictly by `ProviderInstanceId` (never by driver kind).
#[derive(Default)]
pub struct ProviderRegistry {
    instances: RwLock<HashMap<String, Arc<dyn ProviderAdapter>>>,
}

impl ProviderRegistry {
    pub fn register(&self, adapter: Arc<dyn ProviderAdapter>) {
        self.instances
            .write()
            .insert(adapter.instance_id().to_string(), adapter);
    }

    pub fn register_from_config(&self, cfg: &ProviderInstanceConfig) {
        let adapter: Arc<dyn ProviderAdapter> = match cfg.driver_kind.as_str() {
            "claude" => Arc::new(
                ClaudeCliAdapter::new(cfg.instance_id.clone(), cfg.binary_path.as_ref().map(PathBuf::from))
                    .with_config_dir_from_args(&cfg.args),
            ),
            "codex" => Arc::new(CodexAppServerAdapter::new(
                cfg.instance_id.clone(),
                cfg.binary_path.as_ref().map(PathBuf::from),
            )),
            "replay" => Arc::new(ReplayAdapter::new(cfg.instance_id.clone())),
            "replay-alt" => Arc::new(ReplayAdapter::new_alt(cfg.instance_id.clone())),
            _ => Arc::new(AcpStdioAdapter::new(
                cfg.instance_id.clone(),
                cfg.label.clone(),
                cfg.binary_path.clone().unwrap_or_else(|| "acp".into()),
                cfg.args.clone(),
            )),
        };
        self.register(adapter);
    }

    pub fn remove(&self, instance_id: &str) {
        self.instances.write().remove(instance_id);
    }

    pub fn get(&self, instance_id: &str) -> Option<Arc<dyn ProviderAdapter>> {
        self.instances.read().get(instance_id).cloned()
    }

    pub fn list_ids(&self) -> Vec<String> {
        let mut keys: Vec<_> = self.instances.read().keys().cloned().collect();
        keys.sort();
        keys
    }

    pub async fn list_statuses(&self) -> Vec<ProviderInstanceStatus> {
        let adapters: Vec<Arc<dyn ProviderAdapter>> = {
            let map = self.instances.read();
            let mut keys: Vec<_> = map.keys().cloned().collect();
            keys.sort();
            keys.into_iter().filter_map(|k| map.get(&k).cloned()).collect()
        };
        let mut out = Vec::with_capacity(adapters.len());
        for a in adapters {
            let (available, version) = a.health_check().await;
            let sharing = a.subscription_sharing();
            out.push(ProviderInstanceStatus {
                instance_id: a.instance_id().to_string(),
                label: a.label().to_string(),
                driver_kind: a.driver_kind().to_string(),
                available,
                version,
                default_model: a.default_model(),
                models: a.models(),
                capabilities: a.capabilities(),
                auth_required: a.auth_required(),
                subscription_sharing: sharing.is_some(),
                auth_email: sharing.flatten(),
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
    let has_key = v.get("OPENAI_API_KEY").and_then(|k| k.as_str()).is_some_and(|k| !k.is_empty());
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
        let chatgpt = format!(r#"{{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{{"id_token":"{jwt}"}}}}"#);
        assert_eq!(codex_chatgpt_sharing(&chatgpt), Some(Some("dev@example.test".into())));
        assert_eq!(codex_chatgpt_sharing(r#"{"auth_mode":"apikey","OPENAI_API_KEY":"k"}"#), None);
        assert_eq!(codex_chatgpt_sharing(r#"{"OPENAI_API_KEY":"k"}"#), None);
        assert_eq!(codex_chatgpt_sharing(r#"{"OPENAI_API_KEY":null,"tokens":{}}"#), Some(None));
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
        });
        assert_eq!(reg.get("b").unwrap().label(), "Test Agent B");
    }
}

#[cfg(test)]
mod acp_auth_tests {
    use super::*;

    #[test]
    fn acp_credential_and_setup_args_gate_models() {
        let var = "FONDATION_TEST_ACP_KEY_UNSET_7F3A";
        let a = AcpStdioAdapter::new("g", "Gemini", "gemini", vec![format!("FONDATION_CREDENTIAL_ENV={var}"), "--acp".into()]);
        assert_eq!(a.args, vec!["--acp".to_string()]);
        assert_eq!(a.auth_required().as_deref(), Some("credentials"));
        assert!(a.models().is_empty());
        let dir = std::env::temp_dir().join(format!("fondation-acp-auth-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("creds.json");
        let _ = std::fs::remove_file(&file);
        let b = AcpStdioAdapter::new("o", "Other", "other", vec![format!("FONDATION_SETUP_FILE={}", file.display())]);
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
        assert_eq!(claude_config_dir_from_args(&["CLAUDE_CONFIG_DIR=/tmp/work".into()]), Some(PathBuf::from("/tmp/work")));
        assert_eq!(claude_config_dir_from_args(&["--x".into()]), None);
        assert_eq!(claude_config_dir_from_args(&["CLAUDE_CONFIG_DIR=".into()]), None);
        let home = std::env::var("HOME").unwrap();
        assert_eq!(claude_config_dir_from_args(&["CLAUDE_CONFIG_DIR=~/.claude-work".into()]), Some(PathBuf::from(home).join(".claude-work")));
    }
}
