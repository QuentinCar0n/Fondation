//! Native Claude Code CLI adapter (`claude -p --verbose --output-format stream-json`).

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;

/// Shortest time between two activity signs from the other partial events.
const ACTIVITY_EVERY: std::time::Duration = std::time::Duration::from_secs(1);

use async_trait::async_trait;
use fondation_protocol::{
    ModelDescriptor, ProviderCapabilities, RuntimeMode, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::sync::mpsc;

use super::*;

/// How long a turn waits for the CLI to exit once it sent a good `result`.
pub(crate) const CLAUDE_RESULT_WAIT: std::time::Duration = std::time::Duration::from_secs(2);
/// How long a CLI that outlived its `result` may keep running before it is killed.
pub(crate) const CLAUDE_EXIT_GRACE: std::time::Duration = std::time::Duration::from_secs(120);
/// Windows: how long `claude --version` may take before its process tree is killed.
const HEALTH_CHECK_LIMIT: std::time::Duration = std::time::Duration::from_secs(30);
/// How long a turn waits for the CLI to exit after an error `result` (its exit code and stderr
/// help classify the failure). Past it the process exits in the background.
pub(crate) const CLAUDE_ERROR_EXIT_WAIT: std::time::Duration = std::time::Duration::from_secs(10);
/// How long a turn waits for a CLI whose stdout closed without any `result`.
pub(crate) const CLAUDE_NO_RESULT_EXIT_WAIT: std::time::Duration =
    std::time::Duration::from_secs(30);
/// After a `result` with steered messages written during the turn: how long the CLI has to start
/// a next turn for them. Nothing in that time means the turn already took them in.
pub(crate) const CLAUDE_STEER_FOLLOW_UP: std::time::Duration = std::time::Duration::from_secs(20);

/// Stdin of a running Claude turn and the number of steered messages written to it since its
/// last `result`.
pub(crate) struct ClaudeLive {
    stdin: claude_permissions::SharedStdin,
    steers: Arc<std::sync::atomic::AtomicUsize>,
}

/// Drains the output of a CLI that gave its `result` but did not exit, and kills it after
/// [`CLAUDE_EXIT_GRACE`]: never a process left behind, never a full pipe that blocks it. The
/// process tree is held until then (Windows: closing it earlier would end the CLI at once).
pub(crate) fn reap_after_result(
    mut child: tokio::process::Child,
    mut stdout: BufReader<tokio::process::ChildStdout>,
    tree: crate::agent_process::AgentTree,
) {
    tokio::spawn(async move {
        let wait = async {
            let _ = tokio::io::copy(&mut stdout, &mut tokio::io::sink()).await;
            child.wait().await
        };
        match tokio::time::timeout(CLAUDE_EXIT_GRACE, wait).await {
            Ok(status) => tree.finish(status.is_ok_and(|s| s.success())),
            Err(_) => {
                tracing::warn!("claude_exit_after_result_killed");
                let _ = child.kill().await;
                tree.finish(false);
            }
        }
    });
}

/// How one `claude -p` process ended.
pub(crate) struct ClaudeRunOutcome {
    success: bool,
    exit_code: Option<i32>,
    rate_limited: bool,
    /// `--resume` named a session the CLI does not have ("No conversation found").
    resume_missing: bool,
    /// Error text of an `is_error` result line.
    result_error: Option<String>,
    stderr_tail: String,
    /// Assistant text or a tool call reached the timeline.
    output: bool,
    /// The CLI ended at once, before any output, refusing `--include-partial-messages`.
    partial_flag_refused: bool,
}

/// What identifies the Claude program a turn starts: the resolved binary and the files it runs
/// (an npm shim's program, a launcher's script), each with its modification time. Another
/// program, or the same one updated, gives another value.
type BinaryIdentity = Vec<(PathBuf, Option<std::time::SystemTime>)>;

pub struct ClaudeCliAdapter {
    id: String,
    pub(crate) label: String,
    binary: PathBuf,
    pub(crate) default_model: Option<String>,
    running_pids: Mutex<HashMap<String, u32>>,
    /// "Claude accounts": a CLAUDE_CONFIG_DIR folder already signed in on this machine.
    config_dir: Option<PathBuf>,
    /// `claude --version` of the last health check: models whose manifest `minVersion` is above it
    /// are left out of the picker.
    cli_version: Mutex<Option<String>>,
    /// Tool approvals waiting for the user (`--permission-prompt-tool stdio`).
    permissions: claude_permissions::PermissionRegistry,
    /// Stdin of each running turn, for steered messages.
    live: Mutex<HashMap<String, ClaudeLive>>,
    /// Models the CLI offers to this instance's account (`initialize` answer) and the models
    /// the account refused in a real turn ([`claude_models::LiveCatalogCache`]).
    live_catalog: Arc<claude_models::LiveCatalogCache>,
    /// Claude's own task list of each thread, shown as the plan ([`claude_todos`]).
    todos: claude_todos::TodoBoards,
    /// The binary that refused `--include-partial-messages` (an older CLI whose version was not
    /// known yet): its turns run without the flag until it changes.
    partial_refused: Mutex<Option<BinaryIdentity>>,
}

impl ClaudeCliAdapter {
    pub fn new(id: impl Into<String>, binary: Option<PathBuf>) -> Self {
        Self {
            id: id.into(),
            label: "Claude Code".into(),
            binary: binary.unwrap_or_else(|| PathBuf::from("claude")),
            // Model manifest `providers.claudeAgent.defaults.chat` (Opus 5.6 today).
            default_model: model_catalog::default_model("claudeAgent"),
            running_pids: Mutex::new(HashMap::new()),
            config_dir: None,
            cli_version: Mutex::new(None),
            permissions: Default::default(),
            live: Mutex::new(HashMap::new()),
            live_catalog: Default::default(),
            todos: Default::default(),
            partial_refused: Mutex::new(None),
        }
    }

    fn binary_identity(&self) -> BinaryIdentity {
        let cmd = crate::agent_process::agent_command(&self.binary);
        let std_cmd = cmd.as_std();
        let mut files = vec![
            crate::exe(&self.binary),
            PathBuf::from(std_cmd.get_program()),
        ];
        files.extend(
            std_cmd
                .get_args()
                .map(PathBuf::from)
                .filter(|p| p.is_file()),
        );
        files
            .into_iter()
            .map(|p| {
                let modified = std::fs::metadata(&p).and_then(|m| m.modified()).ok();
                (p, modified)
            })
            .collect()
    }

    /// Whether this turn gives `--include-partial-messages`: not to a CLI known to be older than
    /// 1.0.108, nor to the very binary that refused it.
    fn partial_messages_flag(&self) -> bool {
        if !claude_partial::supports_partial_messages(self.cli_version.lock().as_deref()) {
            return false;
        }
        let refused = self.partial_refused.lock().clone();
        refused.is_none_or(|id| id != self.binary_identity())
    }

    /// Default model for a turn without one and for the picker: the configured default (manifest
    /// or instance config), whatever the live list says (the CLI runs models it does not list),
    /// unless the account refused it in a real turn: then its fallback.
    fn effective_default(&self) -> Option<String> {
        let version = self.cli_version.lock().clone();
        self.live_catalog
            .effective_default(self.default_model.clone(), version.as_deref())
    }

    fn fallback_model(&self, rejected: &str) -> Option<String> {
        let version = self.cli_version.lock().clone();
        self.live_catalog.fallback(rejected, version.as_deref())
    }

    /// Failure of a Claude run that did not succeed (code, message, detail).
    fn classify(&self, req: &TurnRequest, out: &ClaudeRunOutcome) -> claude_session::ClaudeFailure {
        let config_root = claude_session::claude_config_root(&req.env, self.config_dir.as_deref());
        let default_root = fondation_platform::paths::home_dir().map(|h| h.join(".claude"));
        let model = claude_turn_model(req.model_id.as_deref(), self.effective_default().as_deref());
        claude_session::classify_failure(&claude_session::FailureInput {
            exit_code: out.exit_code,
            result_error: out.result_error.as_deref(),
            stderr_tail: &out.stderr_tail,
            config_dir: config_root
                .as_deref()
                .filter(|r| Some(*r) != default_root.as_deref()),
            model: model.as_deref(),
        })
    }

    /// Reads the CLI's model list again behind the caller when it is older than the TTL.
    fn refresh_live_catalog_behind(&self) {
        claude_models::refresh_behind(&self.live_catalog, &self.binary, self.config_dir.as_deref());
    }

    /// Time limit of the model list probe (tests use a short one).
    pub fn with_model_probe_timeout(self, timeout: std::time::Duration) -> Self {
        self.live_catalog.set_timeout(timeout);
        self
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
        tx: &mpsc::Sender<ProviderEvent>,
        turn_started: &mut bool,
    ) -> Result<ClaudeRunOutcome, ProviderError> {
        let out = self.run_claude_process(req, resume, tx, turn_started).await;
        self.running_pids.lock().remove(&req.thread_id);
        self.live.lock().remove(&req.thread_id);
        let gone = self.permissions.clear_thread(&req.thread_id);
        close_question_cards(gone, tx).await;
        out
    }

    async fn run_claude_process(
        &self,
        req: &TurnRequest,
        resume: Option<&str>,
        tx: &mpsc::Sender<ProviderEvent>,
        turn_started: &mut bool,
    ) -> Result<ClaudeRunOutcome, ProviderError> {
        let mut cmd = crate::agent_process::agent_command(&self.binary);
        // The account is the instance's, never the daemon's: a daemon started from a Claude Code
        // shell would otherwise hand that shell's account folder to the default instance.
        for var in claude_session::INHERITED_ENV_REMOVED {
            cmd.env_remove(var);
        }
        if let Some(dir) = &self.config_dir {
            cmd.env("CLAUDE_CONFIG_DIR", dir);
        }
        // The plan card needs Claude's to-do tools. The daemon's or the instance's own value wins.
        if std::env::var_os(claude_todos::ENABLE_VAR).is_none() {
            cmd.env(claude_todos::ENABLE_VAR, "1");
        }
        cmd.envs(req.env.iter().cloned());
        cmd.current_dir(&req.cwd)
            .args(["-p", "--verbose", "--output-format", "stream-json"])
            // Hook start and end lines: a slow hook is shown as such, not as a dead turn.
            .arg("--include-hook-events")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        // The reply's text while it is written, and signs of life before it: without them a
        // reply that takes more than the first-output limit to write sends nothing. Only for a
        // CLI that has the option (1.0.108 and later), else the turn would fail.
        // A CLI whose version is not known yet gets it too; if it refuses it, `run_turn` runs
        // the turn again without it (`partial_flag_refused`).
        let partial_flag = self.partial_messages_flag();
        if partial_flag {
            cmd.arg("--include-partial-messages");
        }
        if let Some(sid) = resume {
            cmd.args(["--resume", sid]);
        }

        // Always sends a model: without one in the turn, the instance default (the model the
        // picker shows), never the CLI's own default. Aliases and display names become slugs.
        let model = claude_turn_model(req.model_id.as_deref(), self.effective_default().as_deref());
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
        let (mut child, tree) = crate::agent_process::spawn_agent(&mut cmd)
            .map_err(|e| ProviderError::Unavailable(e.to_string()))?;
        // Taken by the background reap when the CLI outlives its result.
        let mut tree = Some(tree);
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
        let mut todos = self.todos.turn(&req.thread_id, resume.is_some());

        // Drained in the background: the error banner shows its tail, and a chatty CLI never
        // blocks on a full pipe.
        let stderr_task = child
            .stderr
            .take()
            .map(|e| tokio::spawn(claude_session::read_stderr_tail(e)));

        if !*turn_started {
            *turn_started = true;
            let _ = tx
                .send(ProviderEvent::TurnStarted {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                })
                .await;
        }

        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Protocol("missing stdout".into()))?;
        let mut stdout = BufReader::new(stdout);
        let mut line_buf = Vec::new();
        let mut read_error = None;
        // Text of the turn, one row per segment: a tool call closes the segment and the text
        // after it opens a new row, so text and tools keep their true order. Text
        // blocks of one segment are paragraphs of the same row.
        let mut msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
        let mut accumulated = String::new();
        // The text deltas of the message being written (`stream_event`), shown after
        // `accumulated` until the whole message arrives and takes their place.
        let mut live = claude_partial::LiveText::default();
        let mut activity_sent: Option<std::time::Instant> = None;
        // The session id last bound: every line carries it, it is sent once.
        let mut bound_sid: Option<String> = None;
        // A line came on stdout: the CLI took its arguments.
        let mut any_output = false;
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
                Ok(Some(line)) => {
                    any_output = true;
                    line
                }
                Ok(None) => break,
                Err(e) => {
                    read_error = Some(e);
                    break;
                }
            };
            follow_up = false;
            if skipped > skipped_shown {
                skipped_shown = skipped;
                let _ = tx.send(oversized_line_notice(req, "Claude Code")).await;
            }
            if line.trim().is_empty() {
                continue;
            }
            if let Ok(val) = serde_json::from_str::<Value>(&line) {
                // The text deltas not shown yet go out before any other line is handled, so they
                // never wait for a delta that does not come. Not before the whole message, which
                // takes their place.
                let main_line = val.get("parent_tool_use_id").is_none_or(Value::is_null);
                let main_delta = main_line
                    && matches!(
                        claude_partial::stream_event(&val),
                        Some(claude_partial::StreamEvent::TextDelta(_))
                    );
                let assistant_line =
                    main_line && val.get("type").and_then(Value::as_str) == Some("assistant");
                let api_error =
                    val.get("is_api_error_message").and_then(Value::as_bool) == Some(true);
                let whole_message = assistant_line && !api_error;
                // The attempt being written is dropped (a new API message, or the CLI's error
                // text): its text is not sent, and a row that showed it goes back to the text that
                // stands, or empty when nothing stands.
                let dropped = (assistant_line && api_error)
                    || (main_line
                        && matches!(
                            claude_partial::stream_event(&val),
                            Some(claude_partial::StreamEvent::MessageStart)
                        ));
                if dropped {
                    if live.shown() {
                        let _ = tx
                            .send(claude_partial::standing_row(req, &msg_id, &accumulated))
                            .await;
                    }
                    live.clear();
                } else if live.pending() && !main_delta && !whole_message {
                    live.mark_sent(std::time::Instant::now());
                    let text = claude_partial::shown(&accumulated, live.text());
                    let _ = tx
                        .send(claude_partial::streaming_row(req, &msg_id, text))
                        .await;
                }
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
                    .filter(|sid| bound_sid.as_deref() != Some(*sid))
                {
                    bound_sid = Some(sid.to_string());
                    let _ = tx
                        .send(ProviderEvent::SessionBound {
                            thread_id: req.thread_id.clone(),
                            session_id: sid.to_string(),
                        })
                        .await;
                }

                if let Some(change) = hooks.observe(&val) {
                    let status = match change {
                        claude_hooks::HookChange::Started { event, status } => {
                            // Stop hooks run after the final text: that text is done now, so
                            // its row stops streaming while the hook runs. A hook that asks to
                            // continue gets the next text in a new row.
                            if event == "Stop" && !accumulated.is_empty() {
                                let _ = tx
                                    .send(ProviderEvent::ItemUpserted(TurnItem {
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
                                    }))
                                    .await;
                                msg_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
                            }
                            status
                        }
                        claude_hooks::HookChange::Ended { status } => status,
                    };
                    let _ = tx
                        .send(ProviderEvent::ExtensionStatus {
                            thread_id: req.thread_id.clone(),
                            key: claude_hooks::HOOK_STATUS_KEY.into(),
                            text: status,
                        })
                        .await;
                    continue;
                }

                let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
                // The CLI's own error text ("Not logged in · Please run /login") comes as a synthetic
                // assistant message before the error result: the failure row says it, not a reply.
                let api_error_message = val.get("is_api_error_message").and_then(Value::as_bool)
                    == Some(true)
                    || (!any_text && claude_models::model_error_message(&val));
                // A sub-agent's own lines (Task tool): its text and tools are not the reply.
                let sub_agent = val.get("parent_tool_use_id").is_some_and(|p| !p.is_null());
                match kind {
                    "stream_event" => {
                        use claude_partial::StreamEvent as E;
                        match claude_partial::stream_event(&val) {
                            // A new API message (a retried one too): its text starts again.
                            Some(E::MessageStart) if !sub_agent => live.clear(),
                            Some(E::TextDelta(t)) if !sub_agent => {
                                live.push(t);
                                let now = std::time::Instant::now();
                                let len = claude_partial::shown_len(&accumulated, live.text());
                                if live.due(len, now) {
                                    live.mark_sent(now);
                                    let text = claude_partial::shown(&accumulated, live.text());
                                    let _ = tx
                                        .send(claude_partial::streaming_row(req, &msg_id, text))
                                        .await;
                                }
                            }
                            // Thinking, tool input, a block that starts, a sub-agent's text:
                            // the agent works, nothing to show yet.
                            Some(E::TextDelta(_) | E::Content)
                                if activity_sent
                                    .is_none_or(|at| at.elapsed() >= ACTIVITY_EVERY) =>
                            {
                                activity_sent = Some(std::time::Instant::now());
                                let _ = tx
                                    .send(ProviderEvent::AgentActivity {
                                        thread_id: req.thread_id.clone(),
                                        run_id: req.run_id.clone(),
                                    })
                                    .await;
                            }
                            _ => {}
                        }
                    }
                    "assistant" | "user" if sub_agent => {}
                    // Its deltas, if any, are not the reply.
                    "assistant" if api_error_message => live.clear(),
                    "assistant" => {
                        // The whole message takes the place of its deltas.
                        live.clear();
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
                                            let _ = tx
                                                .send(ProviderEvent::ItemUpserted(TurnItem {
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
                                                }))
                                                .await;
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
                                            let _ = tx
                                                .send(ProviderEvent::ItemUpserted(TurnItem {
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
                                                }))
                                                .await;
                                        }
                                    }
                                    Some("tool_use") => {
                                        // The text so far is done: its row stops streaming
                                        // and the text after this tool gets its own row.
                                        if !accumulated.is_empty() {
                                            let _ = tx
                                                .send(ProviderEvent::ItemUpserted(TurnItem {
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
                                                }))
                                                .await;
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
                                        // To-do calls change the plan row once done: no tool row.
                                        if todos.on_call(tool_name, &tool_id, &input) {
                                            continue;
                                        }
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
                                        let _ = tx.send(ProviderEvent::ItemUpserted(item)).await;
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
                                if todos.owns(cid) {
                                    let run = (req.thread_id.as_str(), req.run_id.as_str());
                                    let result = val.get("tool_use_result").unwrap_or(&Value::Null);
                                    if let Some(plan) =
                                        todos.on_result(run, b, result, &content, now_ms())
                                    {
                                        let _ = tx.send(ProviderEvent::ItemUpserted(plan)).await;
                                    }
                                    continue;
                                }
                                if !content.is_empty() {
                                    let _ = tx
                                        .send(ProviderEvent::CommandOutput {
                                            command_id: cid.to_string(),
                                            data: content.as_bytes().to_vec(),
                                        })
                                        .await;
                                }
                                // The call is over: exit code, duration, final status. The item
                                // stays in `tool_items` so a denial can still mark it.
                                if let Some(item) = tool_items.get_mut(cid)
                                    && claude_tools::finish_item(item, b, &content, now_ms())
                                {
                                    let _ =
                                        tx.send(ProviderEvent::ItemUpserted(item.clone())).await;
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
                            close_question_cards(gone, tx).await;
                        }
                    }
                    "result" => {
                        // The turn is over: closing stdin lets the CLI exit (after running any
                        // steered message it already read). Steers written before the close
                        // are counted: `steer_turn` counts under the stdin lock.
                        claude_permissions::close(&stdin).await;
                        let steered = steers.swap(0, std::sync::atomic::Ordering::SeqCst);
                        got_result = true;
                        self.mark_denials(req, &val, &mut tool_items, tx).await;
                        // Calls that never got a result (the turn ended first) stop spinning.
                        for item in tool_items.values_mut() {
                            if claude_tools::stop_unfinished(item, now_ms()) {
                                let _ = tx.send(ProviderEvent::ItemUpserted(item.clone())).await;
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
                                let _ = tx
                                    .send(ProviderEvent::UsageLimited {
                                        thread_id: req.thread_id.clone(),
                                        run_id: req.run_id.clone(),
                                        reset_at_ms,
                                    })
                                    .await;
                            }
                        } else if let Some(res) = val.get("result").and_then(Value::as_str) {
                            // `result` repeats the last text: used only when nothing streamed.
                            if !any_text {
                                accumulated = res.to_string();
                            }
                            if !accumulated.is_empty() {
                                let _ = tx
                                    .send(ProviderEvent::ItemUpserted(TurnItem {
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
                                    }))
                                    .await;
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
            let _ = tx
                .send(ProviderEvent::ExtensionStatus {
                    thread_id: req.thread_id.clone(),
                    key: claude_hooks::HOOK_STATUS_KEY.into(),
                    text: String::new(),
                })
                .await;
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
                if let Some(tree) = tree.take() {
                    reap_after_result(child, stdout, tree);
                }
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
            let _ = tx
                .send(ProviderEvent::TurnUsage {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    usage,
                })
                .await;
        }
        let exited_ok = status.is_some_and(|s| s.success());
        let success = finished_ok || (!got_result && exited_ok);
        if let Some(tree) = tree {
            tree.finish(success && status.is_some());
        }
        Ok(ClaudeRunOutcome {
            success,
            exit_code: status.and_then(|s| s.code()),
            rate_limited,
            resume_missing: resume.is_some() && resume_missing && !success,
            partial_flag_refused: partial_flag
                && !success
                && !any_output
                && claude_session::refused_option(&stderr_tail).as_deref()
                    == Some("--include-partial-messages"),
            result_error,
            stderr_tail,
            output: any_text || !tool_items.is_empty() || todos.called(),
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
        tx: &mpsc::Sender<ProviderEvent>,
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
            let _ = tx
                .send(ProviderEvent::RequestOpened {
                    thread_id: req.thread_id.clone(),
                    run_id: req.run_id.clone(),
                    item,
                })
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
        let _ = tx
            .send(ProviderEvent::RequestOpened {
                thread_id: req.thread_id.clone(),
                run_id: req.run_id.clone(),
                item,
            })
            .await;
    }

    /// Tool calls the turn's `result` lists as refused: their rows show it, and a refusal the
    /// user never saw a card for gets a notice saying why and what to change.
    async fn mark_denials(
        &self,
        req: &TurnRequest,
        result: &Value,
        tool_items: &mut HashMap<String, TurnItem>,
        tx: &mpsc::Sender<ProviderEvent>,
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
                    let _ = tx.send(ProviderEvent::ItemUpserted(item)).await;
                }
            }
            if !tool_use_id.is_empty() && self.permissions.was_asked(tool_use_id) {
                continue;
            }
            let input = d.get("tool_input").cloned().unwrap_or(json!({}));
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
                        message: claude_permissions::denial_notice(tool_name, &input),
                    },
                }))
                .await;
        }
    }
}

/// Cards (question forms and approvals) whose call ended unanswered (process gone, CLI withdrew
/// it) show as closed instead of waiting forever with buttons that do nothing.
pub(crate) async fn close_question_cards(
    gone: Vec<claude_permissions::PendingPermission>,
    tx: &mpsc::Sender<ProviderEvent>,
) {
    close_question_items(gone.into_iter().filter_map(|p| p.card()), tx).await;
}

pub(crate) async fn close_question_items(
    items: impl IntoIterator<Item = TurnItem>,
    tx: &mpsc::Sender<ProviderEvent>,
) {
    for mut item in items {
        if claude_permissions::expire_card(&mut item.kind) {
            item.updated_at_ms = now_ms();
            let _ = tx.send(ProviderEvent::ItemUpserted(item)).await;
        }
    }
}

/// Warning row for an agent message dropped for its size ([`line_reader::MAX_LINE_BYTES`]).
pub(crate) fn oversized_line_notice(req: &TurnRequest, agent: &str) -> ProviderEvent {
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
pub(crate) fn with_lost_session_replay(req: &mut TurnRequest) {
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
    // A picker key `claude-work|claude-opus-5-5` names the account and the model: keep the model.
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
        self.effective_default()
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        // The CLI's live list for this account first, then the model manifest (bundled, local
        // copy or refreshed) filtered by the installed CLI.
        let version = self.cli_version.lock().clone();
        let live = self.live_catalog.catalog();
        model_catalog::claude_models_with_live(version.as_deref(), live.as_ref())
    }
    fn model_source(&self) -> Option<(String, Option<u64>)> {
        // "agent": listed live by the provider (Settings shows "Listed live by ... · 2 min ago").
        self.live_catalog.source()
    }
    async fn refresh_models(&self) {
        // Past the TTL; a failed probe keeps the last good list.
        claude_models::refresh_now(&self.live_catalog, &self.binary, self.config_dir.as_deref())
            .await;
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
        let mut cmd = crate::agent_process::agent_command(&self.binary);
        cmd.arg("--version")
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        match crate::agent_process::short_output(&mut cmd, HEALTH_CHECK_LIMIT).await {
            Ok(out) if out.status.success() => {
                let v = String::from_utf8_lossy(&out.stdout).trim().to_string();
                if !v.is_empty() {
                    *self.cli_version.lock() = Some(v.clone());
                }
                // Healthy: the account's model list is read behind this call when missing or old.
                self.refresh_live_catalog_behind();
                (true, if v.is_empty() { None } else { Some(v) })
            }
            _ => (false, None),
        }
    }

    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::Sender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        // A session whose transcript is gone (cleaned up, or made under another account) is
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
        let mut resume = resume;
        let mut out = self
            .run_claude_once(&req, resume.as_deref(), &tx, &mut turn_started)
            .await?;
        if out.partial_flag_refused {
            // An older CLI: the same turn again without the flag, which this binary keeps
            // until it changes. The user sees one turn.
            tracing::info!(
                thread_id = %req.thread_id,
                "claude refused --include-partial-messages, running the turn without it"
            );
            *self.partial_refused.lock() = Some(self.binary_identity());
            out = self
                .run_claude_once(&req, resume.as_deref(), &tx, &mut turn_started)
                .await?;
        }
        if out.resume_missing {
            // Retried once without `--resume`, with the conversation replayed: the new session id
            // is bound by the retry.
            tracing::warn!(
                thread_id = %req.thread_id,
                "claude resume target not found, retrying without --resume"
            );
            with_lost_session_replay(&mut req);
            resume = None;
            out = self
                .run_claude_once(&req, None, &tx, &mut turn_started)
                .await?;
        }

        // The account refused the model before any reply: remembered as refused (the default
        // moves to its fallback) and the turn runs again once on the fallback, with a notice,
        // instead of failing every message. The thread's stored model is not rewritten.
        let asked = claude_turn_model(req.model_id.as_deref(), self.effective_default().as_deref())
            .map(|m| m.split('[').next().unwrap_or(&m).to_string());
        if !out.success
            && !out.rate_limited
            && !out.output
            && let Some(model) = asked.clone()
            && self.classify(&req, &out).code == "model_not_found"
        {
            self.live_catalog.refuse(&model);
            if let Some(fallback) = self.fallback_model(&model) {
                tracing::warn!(
                    thread_id = %req.thread_id,
                    model = %model,
                    fallback = %fallback,
                    "claude_model_rejected_fallback"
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
                            message: claude_models::fallback_notice(&model, &fallback),
                        },
                    }))
                    .await;
                req.model_id = Some(fallback);
                out = self
                    .run_claude_once(&req, resume.as_deref(), &tx, &mut turn_started)
                    .await?;
            }
        }

        if out.rate_limited {
            return Ok(());
        }
        let used = claude_turn_model(req.model_id.as_deref(), self.effective_default().as_deref())
            .map(|m| m.split('[').next().unwrap_or(&m).to_string());
        if out.success {
            // Access arrived (or never left): the model is offered again as the default.
            if let Some(m) = &used {
                self.live_catalog.accept(m);
            }
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
        } else {
            let failure = self.classify(&req, &out);
            if failure.code == "model_not_found"
                && !out.output
                && let Some(m) = &used
            {
                self.live_catalog.refuse(m);
            }
            tracing::warn!(
                thread_id = %req.thread_id,
                exit_code = ?out.exit_code,
                code = %failure.code,
                "claude turn failed: {}",
                failure.message
            );
            let _ = tx
                .send(ProviderEvent::TurnFailed {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                    code: failure.code,
                    message: failure.message,
                    detail: Some(failure.detail),
                })
                .await;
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
        let mut cmd = crate::agent_process::agent_command(&self.binary);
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
        let model = claude_turn_model(req.model_id.as_deref(), self.effective_default().as_deref());
        if let Some(m) = model.as_deref() {
            cmd.args(["--model", m]);
        }
        cmd.arg("/compact")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        let (mut child, tree) = crate::agent_process::spawn_agent(&mut cmd)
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
        tree.finish(status.is_some_and(|s| s.success()));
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
