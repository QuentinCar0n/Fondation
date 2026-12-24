//! Agent loop of a native turn (plan Task 9): model request, cost, thread rows, tool calls in
//! order, results sent back, until the model ends its turn or a limit, a stop or a cancel ends
//! it.
//!
//! Limits: the daily cost cap is checked before every request, with that request's estimate
//! (prompt at its tier, plus min(`max_tokens`, 4096) of output), and after every reply; the cap
//! is read again from the bot before each request. At most
//! [`MAX_MODEL_REQUESTS_PER_TURN`] requests, and every
//! action (each computer call and `key` repeat, `shell`, `read_file`, `write_file`) counts
//! toward the turn's `max_actions_per_turn`. The turn duration (`max_turn_secs`) is enforced by
//! the supervisor, which cancels `cancel`. A cancel or the global stop ends the loop at once,
//! during a model request, a card wait or a shell run too. A request cut by a cancel is still
//! billed an estimate (text bytes / 3, [`IMAGE_TOKENS_ESTIMATE`] per screenshot, no output),
//! so stops cannot dodge the cap. A request lost after it went out (`MaybeBilled`: a 200
//! unread or not decoded, the connection cut after the send) is billed the same estimate plus
//! min(`max_tokens`, 4096) of output. New attempts after a rate limit or an overload live in
//! the clients only; a request that still fails ends the turn.
//!
//! A reply cut by the output limit or ending for an unknown reason fails the turn: its tool
//! calls (maybe truncated) never run. Computer tool results are redacted, then bounded like the
//! shell's; a command's live output stops after [`COMMAND_OUTPUT_MAX`] bytes. For
//! OpenAI and xAI (no server-side clearing) only the latest screenshots stay in the
//! conversation.
//!
//! Every text that leaves the loop (tool results, thread rows, journal targets, the outcome)
//! passes through the turn's [`Redactor`](super::redact::Redactor). The conversation starts
//! empty every turn (decision 2): only the system prompt carries memory and journal.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use fondation_protocol::TurnItem;
use fondation_providers::ProviderEvent;
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

use super::cost::{
    CostError, CostLedger, ModelRates, Usage, estimated_request_cost_usd, limit_cents, local_day,
    request_cost_usd, usd_to_micro,
};
use super::gate::{ActionGrant, NativeTurnRef, ToolGate};
use super::items::{
    RowStatus, assistant_row, computer_row, file_change_row, read_file_row, set_status, shell_row,
};
use super::local_tools::{FileWrite, SHELL_OUTPUT_TAIL, read_file, run_shell, write_file};
use super::native_policy::{NativeToolCall, ProtectedRoots, decide_native};
use super::paths::resolve;
use super::redact::Redactor;
use super::tools::{NOT_EXECUTED_TEXT, Routed, ToolCatalog, route};
use super::wire::{
    ConvItem, ModelClient, ModelError, ModelReply, ModelRequest, ReplyBlock, StopKind, ToolCall,
    ToolOutput,
};
use crate::computer::computer_tool_specs;
use crate::engine_provider::turn_text;
use crate::inbox::{InboxEntry, InboxOrigin};
use crate::journal::{JournalDecision, JournalOutcome};
use crate::model::{BotMode, NativeVendor};
use crate::policy::{Decision, RefuseReason, effective_mode};
use crate::supervisor::TurnOutcome;

pub use crate::limits::MAX_MODEL_REQUESTS_PER_TURN;
/// Longest computer tool result sent back to the model, like the shell's output tail.
pub const TOOL_RESULT_MAX: usize = SHELL_OUTPUT_TAIL;
/// Bytes of an `html_read` answer: more than a page the bot can write in one reply.
const PAGE_SOURCE_MAX: usize = 128 * 1024;
/// Screenshots kept in the conversation for OpenAI and xAI (the latest ones).
pub const SCREENSHOTS_KEPT: usize = 3;
/// Input tokens counted per screenshot when a request is estimated (cap check, cancel): about
/// what the vendors charge for a 1280x800 capture, whatever its base64 size.
pub const IMAGE_TOKENS_ESTIMATE: u64 = 1_600;
/// Live output (`CommandOutput` events) of one shell command at most; a notice follows.
pub const COMMAND_OUTPUT_MAX: usize = 256 * 1024;
/// Last live chunk of a command whose output went past [`COMMAND_OUTPUT_MAX`].
pub const COMMAND_OUTPUT_CAPPED: &str = "\n[live output capped at 256 KiB]\n";
/// Text that replaces an older screenshot.
pub const SCREENSHOT_REMOVED: &str = "[earlier screenshot removed]";
/// Report of a reply cut by the model's output limit.
pub const MAX_TOKENS_ERROR: &str = "Stopped: the model hit its output limit";
/// `LimitReached` of the daily cost cap (a `BotLimits` field: the supervisor posts
/// "Limit reached: daily cost ($5.00)").
pub const COST_LIMIT_LABEL: &str = "max_cost_usd_per_day";
/// `LimitReached` of the action budget.
pub const ACTION_LIMIT_LABEL: &str = "max_actions_per_turn";
/// `LimitReached` of [`MAX_MODEL_REQUESTS_PER_TURN`].
pub const REQUEST_LIMIT_LABEL: &str = "max_model_requests_per_turn";
/// Result of a call the user denied or did not answer in time.
pub const DENIED_TEXT: &str = "Denied by the user";
/// Result of a call cut or skipped by a cancel or the global stop.
pub const STOPPED_TEXT: &str = "stopped: The turn was stopped. Do not retry.";
/// Report of a turn whose last reply has no text.
pub const TURN_FINISHED: &str = "Turn finished.";
const CARD_FAILED_TEXT: &str =
    "The approval card could not be shown: the action was not performed.";
/// Result of a local call whose bot can no longer be read (deleted, store unavailable).
const BOT_UNAVAILABLE_TEXT: &str =
    "The bot's settings could not be read: the action was not performed.";
/// Longest command (or path) kept in a journal target.
const JOURNAL_COMMAND_MAX: usize = 200;
/// Longest tool name kept in the journal row of a malformed call.
const JOURNAL_TOOL_MAX: usize = 64;

/// Everything a turn's loop needs that does not change during the turn.
pub struct LoopConfig {
    pub vendor: NativeVendor,
    pub model: String,
    pub system: String,
    pub catalog: ToolCatalog,
    /// `~/.fondation/bots/<id>/`: relative paths start here.
    pub bot_dir: PathBuf,
    /// `bot_dir/work`: the shell's folder when the model gives no `cwd`.
    pub work_dir: PathBuf,
    pub home: PathBuf,
    /// Protected locations of the daemon (statted again at every call).
    pub roots: ProtectedRoots,
    /// Origin of the turn's inbox entry: a webhook turn runs as Supervised (`effective_mode`).
    pub origin: InboxOrigin,
    pub rates: ModelRates,
    pub max_cost_usd_per_day: f64,
}

pub struct LoopDeps<'a> {
    pub client: &'a dyn ModelClient,
    pub gate: &'a dyn ToolGate,
    pub ledger: &'a CostLedger,
    pub events: &'a mpsc::Sender<ProviderEvent>,
    pub now_ms: &'a (dyn Fn() -> i64 + Send + Sync),
}

/// First user message of a turn: the entry's text, with P1's webhook preamble when the entry
/// came from a webhook (its data markers are kept as the inbox wrote them).
pub fn first_user_message(entry: &InboxEntry) -> String {
    turn_text(entry)
}

/// Runs one native turn. `first_user` is [`first_user_message`] of the entry.
pub async fn run_loop(
    cfg: &LoopConfig,
    turn: &NativeTurnRef,
    first_user: String,
    deps: LoopDeps<'_>,
    cancel: &CancellationToken,
) -> TurnOutcome {
    let mut run = Run {
        cfg,
        turn,
        deps,
        cancel,
        requests: 0,
        cap_cents: limit_cents(cfg.max_cost_usd_per_day),
    };
    let out = run.turn(first_user).await;
    tracing::info!(
        bot_id = %turn.bot.id,
        requests = run.requests,
        outcome = outcome_kind(&out),
        "bot_native_turn_end"
    );
    masked_outcome(out, turn)
}

fn outcome_kind(o: &TurnOutcome) -> &'static str {
    match o {
        TurnOutcome::Done { .. } => "done",
        TurnOutcome::Failed { .. } => "failed",
        TurnOutcome::Interrupted => "interrupted",
        TurnOutcome::LimitReached(_) => "limit_reached",
    }
}

fn masked_outcome(o: TurnOutcome, turn: &NativeTurnRef) -> TurnOutcome {
    let m = |s: String| turn.redactor.redact(&s).into_owned();
    match o {
        TurnOutcome::Done { report } => TurnOutcome::Done { report: m(report) },
        TurnOutcome::Failed { error } => TurnOutcome::Failed { error: m(error) },
        TurnOutcome::LimitReached(l) => TurnOutcome::LimitReached(m(l)),
        TurnOutcome::Interrupted => TurnOutcome::Interrupted,
    }
}

/// `LimitReached` of a ledger failure: the supervisor posts "Limit reached: <this>".
fn ledger_label(e: &CostError) -> String {
    let r = e.limit_report();
    r.strip_prefix("Limit reached: ").unwrap_or(r).to_string()
}

/// How a call ended, beyond its result.
#[derive(Debug, PartialEq)]
enum CallEnd {
    Normal,
    /// Cut by a cancel or the global stop: the turn ends `Interrupted`.
    Stopped,
    /// The action budget is spent: the turn ends `LimitReached`.
    Limit(String),
}

struct CallResult {
    text: String,
    image: Option<String>,
    is_error: bool,
    end: CallEnd,
}

impl CallResult {
    fn ok(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            image: None,
            is_error: false,
            end: CallEnd::Normal,
        }
    }

    fn error(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            image: None,
            is_error: true,
            end: CallEnd::Normal,
        }
    }

    fn stopped() -> Self {
        Self {
            end: CallEnd::Stopped,
            ..Self::error(STOPPED_TEXT)
        }
    }

    fn limit(which: String) -> Self {
        Self {
            text: format!("limit_reached: {which}"),
            image: None,
            is_error: true,
            end: CallEnd::Limit(which),
        }
    }
}

/// Why a local tool call does not run.
enum NotAllowed {
    /// Model-facing text and the journal decision.
    Refused(String, JournalDecision),
    Stopped,
    Limit(String),
}

struct Run<'a, 'd> {
    cfg: &'a LoopConfig,
    turn: &'a NativeTurnRef,
    deps: LoopDeps<'d>,
    cancel: &'a CancellationToken,
    requests: u32,
    /// The daily cap in cents: the lowest of the turn's start and every read since.
    cap_cents: u64,
}

impl Run<'_, '_> {
    fn now(&self) -> i64 {
        (self.deps.now_ms)()
    }

    fn mask(&self, s: &str) -> String {
        self.turn.redactor.redact(s).into_owned()
    }

    async fn emit(&self, item: &TurnItem) {
        let _ = self
            .deps
            .events
            .send(ProviderEvent::ItemUpserted(item.clone()))
            .await;
    }

    fn stopped(&self) -> bool {
        self.cancel.is_cancelled() || self.deps.gate.stopped()
    }

    async fn turn(&mut self, first_user: String) -> TurnOutcome {
        let mut conversation = vec![ConvItem::User(first_user)];
        loop {
            if self.stopped() {
                return TurnOutcome::Interrupted;
            }
            let req = ModelRequest {
                model: self.cfg.model.clone(),
                system: self.cfg.system.clone(),
                catalog: self.cfg.catalog.clone(),
                conversation: conversation.clone(),
            };
            if let Err(out) = self.cost_open(&req) {
                return out;
            }
            let reply = match self.send(&req).await {
                Ok(r) => r,
                Err(out) => return out,
            };
            let over_cap = self.bill(&reply);
            let mut last_text = None;
            let mut calls = Vec::new();
            for block in &reply.blocks {
                match block {
                    ReplyBlock::Text(t) if !t.trim().is_empty() => {
                        self.emit(&assistant_row(self.turn, t)).await;
                        last_text = Some(t.clone());
                    }
                    ReplyBlock::ToolUse(c) => calls.push(c.clone()),
                    ReplyBlock::Text(_) | ReplyBlock::Thinking(_) => {}
                }
            }
            if let Some(out) = over_cap {
                return out;
            }
            if let StopKind::Refusal(c) = &reply.stop {
                return TurnOutcome::Failed {
                    error: format!("refusal: {}", c.as_deref().unwrap_or("unspecified")),
                };
            }
            // Cut or unknown: the tool calls may be truncated and never run.
            match &reply.stop {
                StopKind::MaxTokens => {
                    return TurnOutcome::Failed {
                        error: MAX_TOKENS_ERROR.into(),
                    };
                }
                StopKind::Other(x) => {
                    return TurnOutcome::Failed {
                        error: format!("Stopped: unexpected stop reason {x}"),
                    };
                }
                _ => {}
            }
            if reply.stop != StopKind::ToolUse || calls.is_empty() {
                return TurnOutcome::Done {
                    report: last_text.unwrap_or_else(|| TURN_FINISHED.to_string()),
                };
            }
            conversation.push(ConvItem::Assistant(reply.assistant.clone()));
            let (outputs, end) = self.run_calls(&calls).await;
            conversation.push(ConvItem::ToolResults(outputs));
            if self.cfg.vendor != NativeVendor::Anthropic {
                prune_screenshots(&mut conversation, SCREENSHOTS_KEPT);
            }
            match end {
                CallEnd::Normal => {}
                CallEnd::Stopped => return TurnOutcome::Interrupted,
                CallEnd::Limit(which) => return TurnOutcome::LimitReached(which),
            }
        }
    }

    /// The day's spend before a request: unreadable, at the cap, or short of room for this
    /// request's estimate ([`Self::estimated_usage`] at its tier), the turn stops before
    /// sending. The bot is read again first: gone (deleted, moved to another thread, or its
    /// store unreadable), the turn ends `Interrupted`, which posts no report to a thread that
    /// may no longer exist. A lowered cap applies now, a raised one from the next turn.
    fn cost_open(&mut self, req: &ModelRequest) -> Result<(), TurnOutcome> {
        let Some(bot) = self.deps.gate.current_bot(self.turn) else {
            tracing::info!(bot_id = %self.turn.bot.id, "bot_native_bot_gone");
            return Err(TurnOutcome::Interrupted);
        };
        self.cap_cents = self
            .cap_cents
            .min(limit_cents(bot.limits.max_cost_usd_per_day));
        let day = local_day(self.now());
        let next = usd_to_micro(request_cost_usd(
            self.cfg.vendor,
            self.cfg.rates,
            &self.estimated_usage(req),
        ));
        match self.deps.ledger.get(&self.turn.bot.id, &day) {
            Err(e) => Err(TurnOutcome::LimitReached(ledger_label(&e))),
            Ok(d)
                if d.cap_reached(self.cap_cents)
                    || d.micro_usd.saturating_add(next) > self.cap_cents.saturating_mul(10_000) =>
            {
                Err(TurnOutcome::LimitReached(COST_LIMIT_LABEL.into()))
            }
            Ok(_) => Ok(()),
        }
    }

    /// A request not answered yet: [`estimated_input_tokens`] in, and
    /// [`estimated_output_tokens`] out.
    fn estimated_usage(&self, req: &ModelRequest) -> Usage {
        Usage {
            input: estimated_input_tokens(req),
            output: estimated_output_tokens(self.cfg.vendor),
            ..Usage::default()
        }
    }

    /// Bills the reply on the local day; `Some` when the cap is now reached (or the ledger
    /// failed): the reply's calls do not run.
    fn bill(&self, reply: &ModelReply) -> Option<TurnOutcome> {
        let now = self.now();
        let day = local_day(now);
        let usd = request_cost_usd(self.cfg.vendor, self.cfg.rates, &reply.usage);
        let billed = reply.usage.billed(self.cfg.vendor);
        match self
            .deps
            .ledger
            .add(&self.turn.bot.id, &day, &billed, usd, now)
        {
            Err(e) => Some(TurnOutcome::LimitReached(ledger_label(&e))),
            Ok(d) if d.cap_reached(self.cap_cents) => {
                Some(TurnOutcome::LimitReached(COST_LIMIT_LABEL.into()))
            }
            Ok(_) => None,
        }
    }

    /// One model request, raced against the cancel. The client makes its own new attempts; an
    /// error left after them ends the turn. A request cut by the cancel is billed an estimate,
    /// and so is one lost after it went out ([`ModelError::MaybeBilled`]).
    async fn send(&mut self, req: &ModelRequest) -> Result<ModelReply, TurnOutcome> {
        if self.requests >= MAX_MODEL_REQUESTS_PER_TURN {
            return Err(TurnOutcome::LimitReached(REQUEST_LIMIT_LABEL.into()));
        }
        self.requests += 1;
        let r = tokio::select! {
            biased;
            () = self.cancel.cancelled() => {
                self.bill_cancelled(req);
                return Err(TurnOutcome::Interrupted);
            }
            r = self.deps.client.send(req) => r,
        };
        let e = match r {
            Ok(reply) => return Ok(reply),
            Err(e) => e,
        };
        let maybe_billed = matches!(e, ModelError::MaybeBilled(_));
        if maybe_billed {
            self.bill_estimate(self.estimated_usage(req));
        }
        let error = match e {
            ModelError::Unauthorized(m) => format!("invalid_api_key: {m}"),
            other => format!("model_error: {other}"),
        };
        tracing::warn!(bot_id = %self.turn.bot.id, maybe_billed, "bot_model_request_failed");
        Err(TurnOutcome::Failed {
            error: self.mask(&error),
        })
    }

    /// Bills a request cut in flight: [`estimated_input_tokens`], no output (plan Task 9).
    fn bill_cancelled(&self, req: &ModelRequest) {
        self.bill_estimate(Usage {
            input: estimated_input_tokens(req),
            ..Usage::default()
        });
    }

    /// Bills an estimated request at the model's long tier (the prompt size is only
    /// estimated). The turn ends anyway, so a ledger error is only logged (by the ledger).
    fn bill_estimate(&self, usage: Usage) {
        let now = self.now();
        let usd = estimated_request_cost_usd(self.cfg.vendor, self.cfg.rates, &usage);
        let _ = self.deps.ledger.add(
            &self.turn.bot.id,
            &local_day(now),
            &usage.billed(self.cfg.vendor),
            usd,
            now,
        );
    }

    /// The calls of one reply, in order, one at a time. After the first failed computer call,
    /// every later call answers [`NOT_EXECUTED_TEXT`] (a failed local call does not stop the
    /// batch); once the action budget is spent, every later call answers `limit_reached`; after
    /// a stop, every later call answers `stopped`.
    async fn run_calls(&mut self, calls: &[ToolCall]) -> (Vec<ToolOutput>, CallEnd) {
        let mut outputs = Vec::with_capacity(calls.len());
        let mut computer_failed = false;
        let mut end = CallEnd::Normal;
        for call in calls {
            let routed = route(call);
            let result = if end == CallEnd::Stopped || self.stopped() {
                self.stopped_row(&routed).await;
                end = CallEnd::Stopped;
                CallResult::stopped()
            } else if let CallEnd::Limit(which) = &end {
                CallResult::limit(which.clone())
            } else if computer_failed {
                CallResult::error(NOT_EXECUTED_TEXT)
            } else {
                let computer = is_computer(call, &routed);
                let r = self.run_call(&call.name, routed).await;
                computer_failed = computer && r.is_error;
                match &r.end {
                    CallEnd::Normal => {}
                    CallEnd::Stopped => end = CallEnd::Stopped,
                    CallEnd::Limit(w) => {
                        if end == CallEnd::Normal {
                            end = CallEnd::Limit(w.clone());
                        }
                    }
                }
                r
            };
            outputs.push(ToolOutput {
                call_id: call.id.clone(),
                toolset: call.toolset.clone(),
                text: self.mask(&result.text),
                image_jpeg_b64: result.image,
                is_error: result.is_error,
            });
        }
        (outputs, end)
    }

    /// Row of a call skipped by a stop, `stopped`.
    async fn stopped_row(&self, routed: &Routed) {
        let mut row = match routed {
            Routed::Computer { tool, args, .. } => computer_row(self.turn, tool, args),
            Routed::Wait(_) => computer_row(self.turn, "wait", &json!({})),
            Routed::Shell { command, cwd, .. } => {
                let cwd = cwd
                    .as_deref()
                    .map_or(self.cfg.work_dir.clone(), PathBuf::from);
                shell_row(self.turn, &command_id(), command, &cwd)
            }
            Routed::ReadFile { path } => read_file_row(self.turn, Path::new(path)),
            Routed::WriteFile { path, .. } => {
                file_change_row(self.turn, Path::new(path), &NO_WRITE)
            }
            Routed::Proactive { tool, args } | Routed::LocalData { tool, args } => {
                computer_row(self.turn, tool, args)
            }
            Routed::Invalid(_)
            | Routed::Team { .. }
            | Routed::Visual { .. }
            | Routed::Secret { .. } => return,
        };
        set_status(&mut row, RowStatus::Stopped, None, None);
        self.emit(&row).await;
    }

    async fn run_call(&mut self, name: &str, routed: Routed) -> CallResult {
        match routed {
            Routed::Invalid(m) => {
                self.journal_refused(&clip(name, JOURNAL_TOOL_MAX), json!({}), Instant::now());
                CallResult::error(m)
            }
            Routed::Wait(d) => self.wait(d).await,
            Routed::Team { tool, args } => {
                let (text, is_error) = self.deps.gate.team(self.turn, &tool, args).await;
                if is_error {
                    CallResult::error(text)
                } else {
                    CallResult::ok(text)
                }
            }
            Routed::Computer { tool, args, repeat } => self.computer(&tool, args, repeat).await,
            Routed::Shell {
                command,
                cwd,
                timeout,
            } => self.shell(&command, cwd.as_deref(), timeout).await,
            Routed::ReadFile { path } => self.read(&path).await,
            Routed::WriteFile { path, content } => self.write(&path, &content).await,
            Routed::Proactive { tool, args } => self.proactive(&tool, &args).await,
            Routed::LocalData { tool, args } => self.local_data(&tool, &args).await,
            Routed::Visual { tool, args } => self.visual(&tool, args).await,
            Routed::Secret { args } => self.secret(args).await,
        }
    }

    /// `request_secret`: its card is its row. A webhook turn gets none, as it gets no Fondation
    /// tool with a provider engine (Ruling I10). A stop closes the card.
    async fn secret(&self, mut args: Value) -> CallResult {
        if self.cfg.origin == InboxOrigin::Webhook {
            return CallResult::error("request_secret: not available in a webhook turn");
        }
        self.turn.redactor.redact_json(&mut args);
        let answer = tokio::select! {
            biased;
            () = self.cancel.cancelled() => return CallResult::stopped(),
            a = self.deps.gate.secret(self.turn, args) => a,
        };
        match answer {
            Ok(text) => CallResult::ok(bounded(&text, &self.turn.redactor)),
            Err(text) => CallResult::error(bounded(&text, &self.turn.redactor)),
        }
    }

    /// A page or a file shown in the chat: the card it makes is its row. A webhook turn gets
    /// none, as it gets no Fondation tool with a provider engine (Ruling I10).
    async fn visual(&self, tool: &str, mut args: Value) -> CallResult {
        if self.cfg.origin == InboxOrigin::Webhook {
            return CallResult::error(format!("{tool}: not available in a webhook turn"));
        }
        self.turn.redactor.redact_json(&mut args);
        match self.deps.gate.visual(self.turn, tool, args).await {
            // A page cut in the middle would come back without its end at the next html_render.
            Ok(text) if tool == "html_read" => {
                CallResult::ok(bounded_to(&text, &self.turn.redactor, PAGE_SOURCE_MAX))
            }
            Ok(text) => CallResult::ok(bounded(&text, &self.turn.redactor)),
            Err(text) => CallResult::error(bounded(&text, &self.turn.redactor)),
        }
    }

    /// A Mail, calendar or reminders tool: read on this Mac through the helper, no card and
    /// no action, shown as the same `fondation-computer` row as the provider engine's.
    async fn local_data(&self, tool: &str, args: &Value) -> CallResult {
        let mut row = computer_row(self.turn, tool, args);
        self.emit(&row).await;
        let (status, result) = match self.deps.gate.local_data(self.turn, tool, args).await {
            Ok(text) => (
                RowStatus::Completed,
                CallResult::ok(bounded(&text, &self.turn.redactor)),
            ),
            Err(text) => (
                RowStatus::Failed,
                CallResult::error(bounded(&text, &self.turn.redactor)),
            ),
        };
        set_status(&mut row, status, None, None);
        self.emit(&row).await;
        result
    }

    /// A proactive tool: the bot's own loop and suggestion files, no card and no action. Its
    /// row is the `fondation-computer` tool row the provider engine shows for the same call.
    async fn proactive(&self, tool: &str, args: &Value) -> CallResult {
        let mut row = computer_row(self.turn, tool, args);
        self.emit(&row).await;
        let (status, result) = match self.deps.gate.proactive(self.turn, tool, args) {
            Ok(text) => (
                RowStatus::Completed,
                CallResult::ok(bounded(&text, &self.turn.redactor)),
            ),
            Err(text) => (
                RowStatus::Failed,
                CallResult::error(bounded(&text, &self.turn.redactor)),
            ),
        };
        set_status(&mut row, status, None, None);
        self.emit(&row).await;
        result
    }

    /// The toolset's `wait`: one action, then a sleep a cancel cuts short.
    async fn wait(&mut self, d: Duration) -> CallResult {
        let started = Instant::now();
        let target = json!({ "ms": u64::try_from(d.as_millis()).unwrap_or(u64::MAX) });
        let (result, decision, outcome) = match self.deps.gate.take_action(self.turn) {
            ActionGrant::Granted => tokio::select! {
                biased;
                () = self.cancel.cancelled() => {
                    (CallResult::stopped(), JournalDecision::Auto, JournalOutcome::Stopped)
                }
                () = tokio::time::sleep(d) => (
                    CallResult::ok(format!("Waited {} ms.", d.as_millis())),
                    JournalDecision::Auto,
                    JournalOutcome::Ok,
                ),
            },
            ActionGrant::LimitReached(which) => (
                CallResult::limit(which),
                JournalDecision::Blocked,
                JournalOutcome::Error,
            ),
            ActionGrant::NoTurn => (
                CallResult::stopped(),
                JournalDecision::Blocked,
                JournalOutcome::Stopped,
            ),
        };
        self.journal("wait", target, decision, outcome, started);
        result
    }

    /// Journal row of a call refused before any policy (malformed, path not placed).
    fn journal_refused(&self, tool: &str, target: Value, started: Instant) {
        self.journal(
            tool,
            target,
            JournalDecision::Blocked,
            JournalOutcome::Error,
            started,
        );
    }

    /// A `fondation-computer` call through the gate, `repeat` times (each one an action).
    async fn computer(&mut self, tool: &str, args: Value, repeat: u32) -> CallResult {
        let mut row = computer_row(self.turn, tool, &args);
        self.emit(&row).await;
        let mut last = None;
        for i in 0..repeat.max(1) {
            if i > 0 && self.stopped() {
                return self
                    .settle(row, RowStatus::Stopped, CallResult::stopped())
                    .await;
            }
            let out = tokio::select! {
                biased;
                () = self.cancel.cancelled() => {
                    return self.settle(row, RowStatus::Stopped, CallResult::stopped()).await;
                }
                o = self.deps.gate.computer(self.turn, tool, args.clone()) => o,
            };
            if let Some(which) = out.limit_reached {
                return self
                    .settle(row, RowStatus::Failed, CallResult::limit(which))
                    .await;
            }
            match out.result {
                Ok(resp) => last = Some(resp),
                Err(text) => {
                    return match (out.decision, out.outcome) {
                        (JournalDecision::Denied | JournalDecision::Timeout, _) => {
                            self.settle(row, RowStatus::Denied, CallResult::error(DENIED_TEXT))
                                .await
                        }
                        (_, JournalOutcome::Stopped) => {
                            self.settle(row, RowStatus::Stopped, CallResult::stopped())
                                .await
                        }
                        _ => {
                            self.settle(row, RowStatus::Failed, CallResult::error(text))
                                .await
                        }
                    };
                }
            }
        }
        let resp = last.expect("at least one call ran");
        let raw = resp.result.clone().unwrap_or_else(|| json!({})).to_string();
        let text = bounded(&raw, &self.turn.redactor);
        let result = CallResult {
            image: resp.screenshot_jpeg_b64,
            ..CallResult::ok(text)
        };
        set_status(&mut row, RowStatus::Completed, None, resp.duration_ms);
        self.emit(&row).await;
        result
    }

    async fn settle(&self, mut row: TurnItem, status: RowStatus, result: CallResult) -> CallResult {
        set_status(&mut row, status, None, None);
        self.emit(&row).await;
        result
    }

    /// Policy, card and action budget of a local tool call. The bot is read again first (mode
    /// and allowed folders, as for a computer call), with the narrower of its mode and the
    /// turn's; the mode the call was judged on comes back with the decision.
    async fn allow(
        &self,
        tool: &str,
        call: NativeToolCall<'_>,
        target: &Value,
    ) -> Result<(JournalDecision, BotMode), NotAllowed> {
        let gate = self.deps.gate;
        if gate.stopped() {
            return Err(NotAllowed::Stopped);
        }
        let Some(mut bot) = gate.current_bot(self.turn) else {
            return Err(NotAllowed::Refused(
                BOT_UNAVAILABLE_TEXT.into(),
                JournalDecision::Blocked,
            ));
        };
        bot.mode = narrower(self.turn.bot.mode, bot.mode);
        let decision = decide_native(
            &bot,
            &self.cfg.bot_dir,
            &call,
            gate.stopped(),
            self.cfg.origin,
            &self.cfg.roots,
        );
        let decision = match decision {
            Decision::Execute => JournalDecision::Auto,
            Decision::Refuse(RefuseReason::Stopped) => return Err(NotAllowed::Stopped),
            Decision::Refuse(reason) => {
                return Err(NotAllowed::Refused(
                    refusal_text(&reason),
                    JournalDecision::Blocked,
                ));
            }
            Decision::AskCard => {
                let answer = tokio::select! {
                    biased;
                    () = self.cancel.cancelled() => return Err(NotAllowed::Stopped),
                    a = gate.approve(self.turn, tool, target) => a,
                };
                match answer {
                    JournalDecision::ApprovedOnce | JournalDecision::ApprovedSession => answer,
                    JournalDecision::Denied | JournalDecision::Timeout => {
                        return Err(NotAllowed::Refused(DENIED_TEXT.into(), answer));
                    }
                    _ if self.stopped() => return Err(NotAllowed::Stopped),
                    _ => {
                        return Err(NotAllowed::Refused(
                            CARD_FAILED_TEXT.into(),
                            JournalDecision::Blocked,
                        ));
                    }
                }
            }
        };
        match gate.take_action(self.turn) {
            ActionGrant::Granted => Ok((decision, bot.mode)),
            ActionGrant::LimitReached(which) => Err(NotAllowed::Limit(which)),
            ActionGrant::NoTurn => Err(NotAllowed::Stopped),
        }
    }

    fn journal(
        &self,
        tool: &str,
        mut target: Value,
        decision: JournalDecision,
        outcome: JournalOutcome,
        started: Instant,
    ) {
        self.turn.redactor.redact_json(&mut target);
        self.deps.gate.journal(
            self.turn,
            super::gate::NativeJournal {
                tool: tool.into(),
                target,
                decision,
                outcome,
                duration_ms: u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
            },
        );
    }

    /// A local call that does not run: its row, journal entry and result.
    async fn not_allowed(
        &self,
        tool: &str,
        mut row: TurnItem,
        target: Value,
        why: NotAllowed,
        started: Instant,
    ) -> CallResult {
        let (status, decision, outcome, result) = match why {
            NotAllowed::Refused(text, d) => {
                let status = if matches!(d, JournalDecision::Denied | JournalDecision::Timeout) {
                    RowStatus::Denied
                } else {
                    RowStatus::Failed
                };
                (status, d, JournalOutcome::Error, CallResult::error(text))
            }
            NotAllowed::Stopped => (
                RowStatus::Stopped,
                JournalDecision::Blocked,
                JournalOutcome::Stopped,
                CallResult::stopped(),
            ),
            NotAllowed::Limit(which) => (
                RowStatus::Failed,
                JournalDecision::Blocked,
                JournalOutcome::Error,
                CallResult::limit(which),
            ),
        };
        set_status(&mut row, status, None, None);
        self.emit(&row).await;
        self.journal(tool, target, decision, outcome, started);
        result
    }

    async fn shell(&mut self, command: &str, cwd: Option<&str>, timeout: Duration) -> CallResult {
        let started = Instant::now();
        let cwd = match cwd {
            None => self.cfg.work_dir.clone(),
            Some(raw) => match resolve(&self.cfg.bot_dir, raw, &self.cfg.home) {
                Ok(p) => p,
                Err(m) => {
                    let target = json!({
                        "command": clip(command, JOURNAL_COMMAND_MAX),
                        "cwd": clip(raw, JOURNAL_COMMAND_MAX),
                    });
                    self.journal_refused("shell", target, started);
                    return CallResult::error(format!("shell: {m}"));
                }
            },
        };
        let id = command_id();
        let mut row = shell_row(self.turn, &id, command, &cwd);
        self.emit(&row).await;
        let target = json!({
            "command": clip(command, JOURNAL_COMMAND_MAX),
            "cwd": cwd.to_string_lossy(),
        });
        let decision = match self
            .allow("shell", NativeToolCall::Shell { cwd: &cwd }, &target)
            .await
        {
            Ok((d, _)) => d,
            Err(why) => return self.not_allowed("shell", row, target, why, started).await,
        };
        // The callback is sync: chunks go through a local queue (at most COMMAND_OUTPUT_MAX
        // bytes, so bounded) and are forwarded in order on the bounded event channel.
        let events = self.deps.events.clone();
        let chunk_id = id.clone();
        let (chunks_tx, mut chunks_rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
        let mut sent = 0usize;
        let mut capped = false;
        let on_chunk = move |c: &[u8]| {
            if capped {
                return;
            }
            let room = COMMAND_OUTPUT_MAX - sent;
            let mut data = c[..c.len().min(room)].to_vec();
            sent += data.len();
            if c.len() > room {
                capped = true;
                data.extend_from_slice(COMMAND_OUTPUT_CAPPED.as_bytes());
            }
            if data.is_empty() {
                return;
            }
            let _ = chunks_tx.send(data);
        };
        let forward = async move {
            while let Some(data) = chunks_rx.recv().await {
                let _ = events
                    .send(ProviderEvent::CommandOutput {
                        command_id: chunk_id.clone(),
                        data,
                    })
                    .await;
            }
        };
        let (cwd_ref, cancel, redactor) = (&cwd, self.cancel, &self.turn.redactor);
        let shell = async move {
            // Owns the callback: the queue closes when the command ends.
            let mut on_chunk = on_chunk;
            run_shell(command, cwd_ref, timeout, cancel, redactor, &mut on_chunk).await
        };
        let (ran, ()) = tokio::join!(shell, forward);
        let (result, outcome, status, exit, ms) = match ran {
            Err(e) => (
                CallResult::error(format!("shell: cannot start the command: {}", e.kind())),
                JournalOutcome::Error,
                RowStatus::Failed,
                None,
                None,
            ),
            Ok(r) if r.cancelled => (
                CallResult::stopped(),
                JournalOutcome::Stopped,
                RowStatus::Stopped,
                r.exit_code,
                Some(r.duration_ms),
            ),
            Ok(r) if r.timed_out => (
                CallResult::error(format!(
                    "timed_out: the command ran longer than {} s and was stopped.\n{}",
                    timeout.as_secs(),
                    r.output
                )),
                JournalOutcome::Error,
                RowStatus::Failed,
                r.exit_code,
                Some(r.duration_ms),
            ),
            Ok(r) => {
                let code = r
                    .exit_code
                    .map_or_else(|| "none".to_string(), |c| c.to_string());
                (
                    CallResult::ok(format!("exit_code: {code}\n{}", r.output)),
                    JournalOutcome::Ok,
                    RowStatus::Completed,
                    r.exit_code,
                    Some(r.duration_ms),
                )
            }
        };
        set_status(&mut row, status, exit, ms);
        self.emit(&row).await;
        self.journal("shell", target, decision, outcome, started);
        result
    }

    async fn read(&mut self, raw: &str) -> CallResult {
        let started = Instant::now();
        let path = match resolve(&self.cfg.bot_dir, raw, &self.cfg.home) {
            Ok(p) => p,
            Err(m) => {
                let target = json!({ "path": clip(raw, JOURNAL_COMMAND_MAX) });
                self.journal_refused("read_file", target, started);
                return CallResult::error(format!("read_file: {m}"));
            }
        };
        let mut row = read_file_row(self.turn, &path);
        self.emit(&row).await;
        let target = json!({ "path": path.to_string_lossy() });
        let decision = match self
            .allow(
                "read_file",
                NativeToolCall::ReadFile { path: &path },
                &target,
            )
            .await
        {
            Ok((d, _)) => d,
            Err(why) => {
                return self
                    .not_allowed("read_file", row, target, why, started)
                    .await;
            }
        };
        let (result, outcome, status) = match read_file(&path) {
            Ok(text) => (
                CallResult::ok(text),
                JournalOutcome::Ok,
                RowStatus::Completed,
            ),
            Err(m) => (
                CallResult::error(format!("read_file: {m}")),
                JournalOutcome::Error,
                RowStatus::Failed,
            ),
        };
        set_status(&mut row, status, None, None);
        self.emit(&row).await;
        self.journal("read_file", target, decision, outcome, started);
        result
    }

    async fn write(&mut self, raw: &str, content: &str) -> CallResult {
        let started = Instant::now();
        let path = match resolve(&self.cfg.bot_dir, raw, &self.cfg.home) {
            Ok(p) => p,
            Err(m) => {
                let target = json!({ "path": clip(raw, JOURNAL_COMMAND_MAX) });
                self.journal_refused("write_file", target, started);
                return CallResult::error(format!("write_file: {m}"));
            }
        };
        let pending = file_change_row(self.turn, &path, &NO_WRITE);
        let target = json!({ "path": path.to_string_lossy() });
        let (decision, mode) = match self
            .allow(
                "write_file",
                NativeToolCall::WriteFile { path: &path },
                &target,
            )
            .await
        {
            Ok(allowed) => allowed,
            Err(why) => {
                return self
                    .not_allowed("write_file", pending, target, why, started)
                    .await;
            }
        };
        let full = effective_mode(mode, self.cfg.origin) == BotMode::FullAccess;
        let (result, outcome) = match write_file(&path, content, full) {
            Ok(w) => {
                let mut row = file_change_row(self.turn, &path, &w);
                row.id = pending.id.clone();
                set_status(&mut row, RowStatus::Completed, None, None);
                self.emit(&row).await;
                (
                    CallResult::ok(format!(
                        "Wrote {}: {} lines added, {} removed.",
                        path.display(),
                        w.added,
                        w.removed
                    )),
                    JournalOutcome::Ok,
                )
            }
            Err(m) => {
                let mut row = pending;
                set_status(&mut row, RowStatus::Failed, None, None);
                self.emit(&row).await;
                (
                    CallResult::error(format!("write_file: {m}")),
                    JournalOutcome::Error,
                )
            }
        };
        self.journal("write_file", target, decision, outcome, started);
        result
    }
}

/// The narrower of two modes (Supervised < Auto < Full access).
fn narrower(a: BotMode, b: BotMode) -> BotMode {
    let rank = |m: BotMode| match m {
        BotMode::Supervised => 0,
        BotMode::Auto => 1,
        BotMode::FullAccess => 2,
    };
    if rank(a) <= rank(b) { a } else { b }
}

/// A file row before its write: no line counted yet.
const NO_WRITE: FileWrite = FileWrite {
    created: false,
    added: 0,
    removed: 0,
};

/// `text` redacted, then cut to [`TOOL_RESULT_MAX`] bytes (on a character boundary) with the
/// size cut. Redacting first means a key across the cut never shows in part.
fn bounded(text: &str, redactor: &Redactor) -> String {
    bounded_to(text, redactor, TOOL_RESULT_MAX)
}

fn bounded_to(text: &str, redactor: &Redactor, max: usize) -> String {
    let text = redactor.redact(text);
    if text.len() <= max {
        return text.into_owned();
    }
    let mut end = max;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}\n[truncated {} bytes]", &text[..end], text.len() - end)
}

/// Output tokens counted for a request not answered yet (the check before sending, a reply
/// lost after the send): the clients' `max_tokens`, at most 4 096. Why 4 096, and the other
/// output estimates: see "Output estimates" in `cost.rs`.
fn estimated_output_tokens(vendor: NativeVendor) -> u64 {
    let max_tokens = match vendor {
        NativeVendor::Anthropic => super::anthropic::MAX_TOKENS,
        NativeVendor::Xai | NativeVendor::Openai => super::openai_compat::MAX_COMPLETION_TOKENS,
    };
    u64::from(max_tokens).min(4_096)
}

/// Input tokens of a request as sent, about: its text (system, tools, conversation) at one
/// token per 3 bytes, plus [`IMAGE_TOKENS_ESTIMATE`] per screenshot. Base64 bytes are not
/// counted: vendors bill images by their pixel size, far below base64 bytes / 3.
fn estimated_input_tokens(req: &ModelRequest) -> u64 {
    let tools: usize = req
        .catalog
        .custom
        .iter()
        .map(|t| t.name.len() + t.description.len() + t.input_schema.to_string().len())
        .sum();
    let mut images: u64 = 0;
    let conversation: usize = req
        .conversation
        .iter()
        .map(|item| match item {
            ConvItem::User(t) => t.len(),
            ConvItem::Assistant(v) => v.to_string().len(),
            ConvItem::ToolResults(outs) => outs
                .iter()
                .map(|o| {
                    images += u64::from(o.image_jpeg_b64.is_some());
                    o.call_id.len() + o.text.len()
                })
                .sum(),
        })
        .sum();
    let text_bytes = req.system.len() + req.model.len() + tools + conversation;
    (text_bytes / 3) as u64 + images * IMAGE_TOKENS_ESTIMATE
}

/// Keeps the `keep` latest screenshots of the conversation; older ones become
/// [`SCREENSHOT_REMOVED`] in their result text.
fn prune_screenshots(conversation: &mut [ConvItem], keep: usize) {
    let mut seen = 0;
    for item in conversation.iter_mut().rev() {
        let ConvItem::ToolResults(outs) = item else {
            continue;
        };
        for o in outs.iter_mut().rev() {
            if o.image_jpeg_b64.is_none() {
                continue;
            }
            seen += 1;
            if seen > keep {
                o.image_jpeg_b64 = None;
                o.text = if o.text.is_empty() {
                    SCREENSHOT_REMOVED.to_string()
                } else {
                    format!("{}\n{SCREENSHOT_REMOVED}", o.text)
                };
            }
        }
    }
}

fn command_id() -> String {
    format!("cmd_{}", uuid::Uuid::now_v7().simple())
}

fn clip(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max).collect();
    out.push_str("...");
    out
}

/// A member of the computer toolset or a `fondation-computer` tool (its failure stops the
/// batch).
fn is_computer(call: &ToolCall, routed: &Routed) -> bool {
    matches!(routed, Routed::Computer { .. } | Routed::Wait(_))
        || call.toolset.is_some()
        || computer_tool_specs().iter().any(|s| s.name == call.name)
}

/// Model-facing text of a local call the policy refuses.
fn refusal_text(reason: &RefuseReason) -> String {
    match reason {
        RefuseReason::ProtectedPath => {
            "protected_path: Fondation keeps this location out of reach of bots.".into()
        }
        RefuseReason::Stopped => STOPPED_TEXT.into(),
        RefuseReason::ScreenLocked => "screen_locked".into(),
        RefuseReason::UserTookControl => "user_took_control".into(),
        RefuseReason::LimitReached(w) => format!("limit_reached: {w}"),
        RefuseReason::SessionKey | RefuseReason::CaptureKey => "key_refused".into(),
    }
}
