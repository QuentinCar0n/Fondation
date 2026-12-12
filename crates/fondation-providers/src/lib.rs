use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_protocol::{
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
}

#[async_trait]
pub trait ProviderAdapter: Send + Sync {
    fn instance_id(&self) -> &str;
    fn label(&self) -> &str;
    fn driver_kind(&self) -> &str;
    fn default_model(&self) -> Option<String>;
    fn models(&self) -> Vec<ModelDescriptor>;
    fn capabilities(&self) -> ProviderCapabilities;
    async fn health_check(&self) -> (bool, Option<String>);
    async fn run_turn(
        &self,
        req: TurnRequest,
        events_tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError>;
    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError>;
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

// ── 1. Deterministic Replay Adapter (CI, Benchmarks & Interactive Full-Card Testing) ──

pub struct ReplayAdapter {
    id: String,
    pending_resolvers: Mutex<HashMap<String, oneshot::Sender<(bool, Option<String>)>>>,
}

impl ReplayAdapter {
    pub fn new(id: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            pending_resolvers: Mutex::new(HashMap::new()),
        }
    }
}

#[async_trait]
impl ProviderAdapter for ReplayAdapter {
    fn instance_id(&self) -> &str {
        &self.id
    }
    fn label(&self) -> &str {
        "Replay (Deterministic)"
    }
    fn driver_kind(&self) -> &str {
        "replay"
    }
    fn default_model(&self) -> Option<String> {
        Some("replay-v1".into())
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        vec![ModelDescriptor {
            id: "replay-v1".into(),
            label: "Replay v1 (Local)".into(),
            context_window: 200_000,
            supports_reasoning: true,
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
                    "Analyzing request on `{}` in {:?} / {:?} mode.",
                    req.cwd.display(),
                    req.runtime_mode,
                    req.interaction_mode
                ),
                duration_ms: Some(18),
                collapsed: true,
            },
        }));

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
                        command: Some("git push origin main".into()),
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
                    kind: TurnItemKind::UserInputRequest {
                        request_id: req_id,
                        prompt: "Quel transport privilégier sur réseau mobile ?".into(),
                        options: vec![
                            "QUIC 0-RTT (Recommandé)".into(),
                            "WebSocket binaire zstd".into(),
                        ],
                        answer: None,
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
                    title: "Plan d'exécution Fondation Ultra".into(),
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
                    title: "Latence moyenne Fondation Ultra".into(),
                    html: "<div style='font-family:-apple-system;padding:12px;color:#ECEBE8;background:#171715;border-radius:10px'><strong>Cold start:</strong> 29.9 ms · <strong>RSS:</strong> 10.9 MiB</div>".into(),
                    height_px: 72,
                },
            }));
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
        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now + 3,
            updated_at_ms: now + 3,
            kind: TurnItemKind::CommandExecution {
                command_id: cmd_id.clone(),
                command: "cargo test -p fondation-protocol".into(),
                cwd: Some(req.cwd.display().to_string()),
                exit_code: Some(0),
                duration_ms: Some(12),
            },
        }));
        let _ = tx.send(ProviderEvent::CommandOutput {
            command_id: cmd_id,
            data: b"running 2 tests\ntest tests::capability_clamp_never_emulates_unsupported_mode ... ok\ntest tests::wire_frame_roundtrip_and_compression ... ok\ntest result: ok. 2 passed; 0 failed\n".to_vec(),
        });

        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let reply = format!(
            "[Replay] Exécuté sur `{}` ({:?}) pour : « {} ».\n\nToutes les assertions déterministes sont validées par `fondationd`.",
            req.cwd.display(),
            req.runtime_mode,
            req.text
        );
        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
            id: msg_id,
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now + 4,
            updated_at_ms: now + 4,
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
}

impl ClaudeCliAdapter {
    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            label: "Claude Code".into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("claude")),
            default_model: Some("claude-sonnet-4-6".into()),
            running_pids: Mutex::new(HashMap::new()),
        }
    }
}

#[async_trait]
impl ProviderAdapter for ClaudeCliAdapter {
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
            },
            ModelDescriptor {
                id: "claude-sonnet-4-6".into(),
                label: "Claude Sonnet 4.6".into(),
                context_window: 1_000_000,
                supports_reasoning: true,
            },
            ModelDescriptor {
                id: "claude-haiku-4-5".into(),
                label: "Claude Haiku 4.5".into(),
                context_window: 200_000,
                supports_reasoning: true,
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
        let pid = { self.running_pids.lock().remove(thread_id) };
        if let Some(pid) = pid {
            let _ = Command::new("kill")
                .args(["-TERM", &pid.to_string()])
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
            },
            ModelDescriptor {
                id: "gpt-5.4".into(),
                label: "GPT-5.4".into(),
                context_window: 400_000,
                supports_reasoning: true,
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
        let pid = { self.running_pids.lock().remove(thread_id) };
        if let Some(pid) = pid {
            let _ = Command::new("kill")
                .args(["-TERM", &pid.to_string()])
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
    running_pids: Mutex<HashMap<String, u32>>,
}

impl AcpStdioAdapter {
    pub fn new(
        id: impl Into<String>,
        label: impl Into<String>,
        command: impl Into<String>,
        args: Vec<String>,
    ) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            command: command.into(),
            args,
            running_pids: Mutex::new(HashMap::new()),
        }
    }
}

#[async_trait]
impl ProviderAdapter for AcpStdioAdapter {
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
        vec![ModelDescriptor {
            id: "acp-default".into(),
            label: format!("{} (ACP Default)", self.label),
            context_window: 200_000,
            supports_reasoning: true,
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
                } else if v.get("id") == Some(&json!(2)) {
                    let sid = v
                        .pointer("/result/sessionId")
                        .and_then(Value::as_str)
                        .unwrap_or("s1")
                        .to_string();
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
        let pid = { self.running_pids.lock().remove(thread_id) };
        if let Some(pid) = pid {
            let _ = Command::new("kill")
                .args(["-TERM", &pid.to_string()])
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
            "claude" => Arc::new(ClaudeCliAdapter::new(
                cfg.instance_id.clone(),
                cfg.binary_path.as_ref().map(PathBuf::from),
            )),
            "codex" => Arc::new(CodexAppServerAdapter::new(
                cfg.instance_id.clone(),
                cfg.binary_path.as_ref().map(PathBuf::from),
            )),
            "replay" => Arc::new(ReplayAdapter::new(cfg.instance_id.clone())),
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
            out.push(ProviderInstanceStatus {
                instance_id: a.instance_id().to_string(),
                label: a.label().to_string(),
                driver_kind: a.driver_kind().to_string(),
                available,
                version,
                default_model: a.default_model(),
                models: a.models(),
                capabilities: a.capabilities(),
            });
        }
        out
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}
