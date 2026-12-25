//! Native Codex adapter (`codex app-server`, JSON-RPC 2.0 over stdio).

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_protocol::{
    ModelDescriptor, ProviderCapabilities, RuntimeMode, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{mpsc, oneshot};

use super::*;

pub struct CodexAppServerAdapter {
    id: String,
    binary: PathBuf,
    /// `CODEX_HOME` of an account instance; `None` keeps the inherited environment.
    codex_home: Option<PathBuf>,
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
    /// The turn a message can join, with its Codex thread and turn ids. The daemon announces a
    /// turn before its process runs and Codex names it later still: a message sent in these first
    /// seconds waits for the name (#11).
    async fn steerable_turn(
        &self,
        thread_id: &str,
    ) -> Result<(CodexLive, String, String), ProviderError> {
        let started = std::time::Instant::now();
        loop {
            let live = self.live.lock().get(thread_id).cloned();
            let (refusal, wait) = match live {
                None => ("no running Codex turn", CODEX_SPAWN_WAIT),
                Some(l) if l.cancelled.load(std::sync::atomic::Ordering::SeqCst) => {
                    ("the Codex turn is stopping", std::time::Duration::ZERO)
                }
                Some(l) => match (l.codex_thread.clone(), l.turn_id.clone()) {
                    (Some(codex_thread), Some(turn_id)) => return Ok((l, codex_thread, turn_id)),
                    _ => ("the Codex turn has not started yet", CODEX_STEER_WAIT),
                },
            };
            if started.elapsed() >= wait {
                return Err(ProviderError::Unavailable(refusal.into()));
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    }

    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("codex")),
            codex_home: None,
            running_pids: Arc::new(Mutex::new(HashMap::new())),
            live: Mutex::new(HashMap::new()),
            approvals: Default::default(),
            catalog: Mutex::new(None),
        }
    }

    /// Reads `CODEX_HOME=<path>` from the instance args (`~` expands to $HOME).
    pub fn with_home_from_args(mut self, args: &[String]) -> Self {
        self.codex_home = codex_home_from_args(args);
        self
    }

    /// `codex` with the instance's `CODEX_HOME` when it has one.
    fn command(&self) -> Command {
        let mut cmd = Command::new(exe(&self.binary));
        if let Some(home) = &self.codex_home {
            cmd.env("CODEX_HOME", home);
        }
        cmd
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
            self.command()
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
        tx: &mpsc::Sender<ProviderEvent>,
    ) -> Result<CodexRunEnd, ProviderError> {
        let efforts = self.supported_efforts(model);
        let mut child = self
            .command()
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
                let _ = tx.send(oversized_line_notice(req, "Codex")).await;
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
                let _ = tx
                    .send(ProviderEvent::SessionBound {
                        thread_id: req.thread_id.clone(),
                        session_id: codex_tid.clone(),
                    })
                    .await;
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
                if let Some(sandbox) = codex_turn_sandbox(req.runtime_mode, &v) {
                    turn["params"]["sandboxPolicy"] = sandbox;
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
                        close_question_items(gone.into_iter().filter_map(|p| p.card()), tx).await;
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
                let _ = tx.send(ev).await;
            }
        }

        // Text streamed so far stays, closed, above any failure row; unfinished tools stop.
        for ev in timeline.finish(now_ms()) {
            let _ = tx.send(ev).await;
        }
        // Stdin closed first: Codex saves the thread and exits; killed only past the grace.
        // Exited on its own (crash, refused start): its code and last stderr lines say why.
        let exited = stop_child_gracefully(&mut child, &stdin).await;
        let stderr_tail = bounded_stderr_tail(stderr_task).await;
        self.running_pids.lock().remove(&req.thread_id);
        self.live.lock().remove(&req.thread_id);
        // Cards still open belong to a process that is gone: answers to them go nowhere.
        let gone = self.approvals.drain_thread(&req.thread_id);
        close_question_items(gone.into_iter().filter_map(|p| p.card()), tx).await;
        close_question_items(self.approvals.take_closed(&req.thread_id), tx).await;
        if let Some(usage) = usage.finish() {
            let _ = tx
                .send(ProviderEvent::TurnUsage {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    usage,
                })
                .await;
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
        let home = self
            .codex_home
            .clone()
            .or_else(|| std::env::var_os("CODEX_HOME").map(PathBuf::from))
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
        // Model manifest `providers.codex.defaults.chat` when the CLI offers it, else its first model.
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
            mcp_unchecked: false,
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
        match self
            .command()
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
        tx: mpsc::Sender<ProviderEvent>,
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
        let _ = tx
            .send(ProviderEvent::TurnStarted {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
            })
            .await;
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
            let _ = tx
                .send(ProviderEvent::ItemUpserted(TurnItem {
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
                }))
                .await;
            end = self.run_codex_once(&mut req, &fallback, &tx).await?;
        }
        if let Some(f) = end.failure {
            // A usage limit pauses the thread (like Claude's) instead of failing it. Codex gives
            // no reset time here: one hour ahead, never "now" (an immediate resume would loop).
            if f.code == "usage_limit" {
                let _ = tx
                    .send(ProviderEvent::UsageLimited {
                        thread_id: req.thread_id,
                        run_id: req.run_id,
                        reset_at_ms: now_ms() + 3_600_000,
                    })
                    .await;
                return Ok(());
            }
            let _ = tx
                .send(ProviderEvent::TurnFailed {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                    code: f.code,
                    message: f.message,
                    detail: f.detail,
                })
                .await;
            return Ok(());
        }
        let _ = tx
            .send(ProviderEvent::TurnCompleted {
                thread_id: req.thread_id,
                run_id: req.run_id,
            })
            .await;
        Ok(())
    }

    async fn steer_turn(
        &self,
        thread_id: &str,
        steer_id: &str,
        text: &str,
    ) -> Result<(), ProviderError> {
        let (live, codex_thread, turn_id) = self.steerable_turn(thread_id).await?;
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
        let mut child = self
            .command()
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
        // Stop: open cards are answered `cancel` and the turn is interrupted, so Codex ends it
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
pub(crate) const CODEX_INTERRUPT_GRACE: std::time::Duration = std::time::Duration::from_secs(5);

/// Answers awaited by requests sent on a live Codex connection (`turn/steer`), by string id.
pub(crate) type CodexWaiters = Arc<Mutex<HashMap<String, oneshot::Sender<Value>>>>;

/// Most time a native compaction (`compact_session`) may take.
pub(crate) const COMPACT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);

/// Writes `line` to a provider's stdin, failing when the process is gone.
pub(crate) async fn write_line_checked(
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

/// How long `steer_turn` waits for the process of a turn that was just announced.
const CODEX_SPAWN_WAIT: std::time::Duration = std::time::Duration::from_secs(1);

/// How long `steer_turn` waits for Codex to accept a steered message.
pub(crate) const CODEX_STEER_WAIT: std::time::Duration = std::time::Duration::from_secs(15);

/// Live state of a running Codex turn, shared with approval answers, steer and Stop.
#[derive(Clone)]
pub(crate) struct CodexLive {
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
        tx: &mpsc::Sender<ProviderEvent>,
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
            let _ = tx
                .send(ProviderEvent::RequestOpened {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    item,
                })
                .await;
            return;
        }
        if !codex_approvals::opens_card(method, &params) {
            tracing::info!(thread_id = %req.thread_id, method, "codex_server_request_unsupported");
            claude_permissions::write_line(
                stdin,
                &codex_approvals::unsupported_answer_line(rpc_id, method),
            )
            .await;
            if !cancelled.load(std::sync::atomic::Ordering::SeqCst)
                && let Some(message) = codex_approvals::refused_notice(method, &params)
            {
                let now = now_ms();
                let _ = tx
                    .send(ProviderEvent::ItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: req.thread_id.clone(),
                        run_id: req.run_id.clone(),
                        ordinal: 0,
                        created_at_ms: now,
                        updated_at_ms: now,
                        kind: TurnItemKind::SystemNotice {
                            level: "warning".into(),
                            message,
                        },
                    }))
                    .await;
            }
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
        let _ = tx
            .send(ProviderEvent::RequestOpened {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                item,
            })
            .await;
    }

    /// Open approval cards of a thread (tests and diagnostics).
    pub fn open_approvals(&self, thread_id: &str) -> usize {
        self.approvals.open_count(thread_id)
    }
}

/// `CODEX_HOME=<path>` entry of a Codex instance's args, `~/` expanded.
pub fn codex_home_from_args(args: &[String]) -> Option<PathBuf> {
    let raw = args
        .iter()
        .find_map(|a| a.strip_prefix("CODEX_HOME="))?
        .trim();
    if raw.is_empty() {
        return None;
    }
    Some(claude_session::expand_home(raw))
}
