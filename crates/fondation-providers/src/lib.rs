use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_protocol::{
    InteractionMode, ProviderCapabilities, RuntimeMode, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde_json::Value;
use thiserror::Error;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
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

#[derive(Debug, Clone)]
pub struct TurnRequest {
    pub thread_id: String,
    pub run_id: String,
    pub cwd: PathBuf,
    pub text: String,
    pub model_id: Option<String>,
    pub runtime_mode: RuntimeMode,
    pub interaction_mode: InteractionMode,
    pub mcp_endpoint_url: Option<String>,
    pub handoff_context: Option<String>,
}

#[derive(Debug, Clone)]
pub enum ProviderEvent {
    TurnStarted {
        thread_id: String,
        run_id: String,
    },
    ItemUpserted(TurnItem),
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
    fn driver_kind(&self) -> &str;
    fn capabilities(&self) -> ProviderCapabilities;
    async fn health_check(&self) -> bool;
    async fn run_turn(
        &self,
        req: TurnRequest,
        events_tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError>;
    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError>;
}

// ── 1. Deterministic Replay Adapter (CI, Benchmarks & Zero-Cost UI Testing) ──

pub struct ReplayAdapter {
    id: String,
}

impl ReplayAdapter {
    pub fn new(id: impl Into<String>) -> Self {
        Self { id: id.into() }
    }
}

#[async_trait]
impl ProviderAdapter for ReplayAdapter {
    fn instance_id(&self) -> &str {
        &self.id
    }
    fn driver_kind(&self) -> &str {
        "replay"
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
    async fn health_check(&self) -> bool {
        true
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

        let cmd_id = format!("cmd_{}", uuid::Uuid::now_v7().simple());
        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now,
            updated_at_ms: now,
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
            data: b"running 2 tests ... ok. 2 passed; 0 failed\n".to_vec(),
        });

        let msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let reply = format!(
            "[Replay] Reçu sur `{}` ({:?}) : « {} ».\n\nExécution déterministe validée par `fondationd`.",
            req.cwd.display(),
            req.runtime_mode,
            req.text
        );
        let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
            id: msg_id,
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now + 1,
            updated_at_ms: now + 1,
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
}

// ── 2. Native Claude Code CLI Adapter (`claude -p --output-format stream-json`) ──

pub struct ClaudeCliAdapter {
    id: String,
    binary: PathBuf,
    running_pids: Mutex<HashMap<String, u32>>,
}

impl ClaudeCliAdapter {
    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("claude")),
            running_pids: Mutex::new(HashMap::new()),
        }
    }
}

#[async_trait]
impl ProviderAdapter for ClaudeCliAdapter {
    fn instance_id(&self) -> &str {
        &self.id
    }
    fn driver_kind(&self) -> &str {
        "claude"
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

    /// Passive health check: checks executable presence without opening any session or MCP server.
    async fn health_check(&self) -> bool {
        Command::new(&self.binary)
            .arg("--version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await
            .map(|s| s.success())
            .unwrap_or(false)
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

        // Never send "Default" sentinel to provider.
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

        let mut child = cmd.spawn().map_err(|e| ProviderError::Unavailable(e.to_string()))?;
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

        while let Ok(Some(line)) = lines.next_line().await {
            if line.trim().is_empty() {
                continue;
            }
            if let Ok(val) = serde_json::from_str::<Value>(&line) {
                let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
                match kind {
                    "assistant" => {
                        if let Some(blocks) = val
                            .pointer("/message/content")
                            .and_then(Value::as_array)
                        {
                            for b in blocks {
                                if b.get("type").and_then(Value::as_str) == Some("text") {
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
                            }
                        }
                    }
                    "result" => {
                        if let Some(res) = val.get("result").and_then(Value::as_str) {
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
            let _ = Command::new("kill").args(["-TERM", &pid.to_string()]).status().await;
        }
        Ok(())
    }
}

// ── 3. Strict Generic ACP Adapter (JSON-RPC 2.0 over stdio) ──

pub struct AcpStdioAdapter {
    id: String,
    command: String,
    args: Vec<String>,
}

impl AcpStdioAdapter {
    pub fn new(id: impl Into<String>, command: impl Into<String>, args: Vec<String>) -> Self {
        Self {
            id: id.into(),
            command: command.into(),
            args,
        }
    }
}

#[async_trait]
impl ProviderAdapter for AcpStdioAdapter {
    fn instance_id(&self) -> &str {
        &self.id
    }
    fn driver_kind(&self) -> &str {
        "acp"
    }
    fn capabilities(&self) -> ProviderCapabilities {
        // Strict ACP: declare only portable baseline capabilities.
        ProviderCapabilities {
            can_resume_session: true,
            can_stream_reasoning: true,
            supported_runtime_modes: vec![RuntimeMode::Supervised, RuntimeMode::FullAccess],
            ..Default::default()
        }
    }
    async fn health_check(&self) -> bool {
        Command::new("which")
            .arg(&self.command)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await
            .map(|s| s.success())
            .unwrap_or(false)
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

        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing acp stdin".into()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing acp stdout".into()))?;

        let init = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "protocolVersion": 1, "clientInfo": { "name": "fondation-ultra", "version": "0.1.0" } }
        });
        stdin.write_all(format!("{init}\n").as_bytes()).await?;
        stdin.flush().await?;

        let _ = tx.send(ProviderEvent::TurnStarted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        });

        let mut reader = BufReader::new(stdout).lines();
        if let Ok(Some(resp)) = reader.next_line().await {
            let _ = tx.send(ProviderEvent::ItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                ordinal: 0,
                created_at_ms: now_ms(),
                updated_at_ms: now_ms(),
                kind: TurnItemKind::SystemNotice {
                    level: "info".into(),
                    message: format!("ACP session initialized: {}", resp.chars().take(120).collect::<String>()),
                },
            }));
        }
        let _ = child.kill().await;
        let _ = tx.send(ProviderEvent::TurnCompleted {
            thread_id: req.thread_id,
            run_id: req.run_id,
        });
        Ok(())
    }
    async fn cancel_turn(&self, _thread_id: &str) -> Result<(), ProviderError> {
        Ok(())
    }
}

/// Registry routing strictly by `ProviderInstanceId` (never by driver kind).
#[derive(Default)]
pub struct ProviderRegistry {
    instances: HashMap<String, Arc<dyn ProviderAdapter>>,
}

impl ProviderRegistry {
    pub fn register(&mut self, adapter: Arc<dyn ProviderAdapter>) {
        self.instances
            .insert(adapter.instance_id().to_string(), adapter);
    }
    pub fn get(&self, instance_id: &str) -> Option<Arc<dyn ProviderAdapter>> {
        self.instances.get(instance_id).cloned()
    }
    pub fn list_ids(&self) -> Vec<String> {
        let mut keys: Vec<_> = self.instances.keys().cloned().collect();
        keys.sort();
        keys
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}
