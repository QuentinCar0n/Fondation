//! Gateway of a `fondation-computer` tool call (SPEC section 2.3), shared by the MCP server of
//! the provider engines ([`super::mcp`]) and the native engine ([`SupervisorToolGate`]).
//!
//! Reads (`screenshot`, `ax_tree`, `app_list`): policy check, helper call, full capture kept in
//! [`ScreenSlots`](crate::ScreenSlots), thumbnail and journal entry. Actions add the target
//! resolved by the helper (`inspect`), the action budget, approval cards and the bot side
//! effects of helper failures (pause, block). Every call leaves exactly one journal row.

use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use parking_lot::Mutex;
use serde_json::{Map, Value, json};

use crate::BotsRuntime;
use crate::approvals::{CardAnswer, PendingCard};
use crate::computer::tools::computer_tool_specs;
use crate::computer::{HelperError, HelperRequest, HelperResponse, InspectResult, inspect_in};
use crate::engine_native::gate::{
    ActionGrant, GateOutcome, NativeJournal, NativeTurnRef, ToolGate,
};
use crate::engine_native::redact::Redactor;
use crate::host::{BotEvent, CardRequest};
use crate::journal::{JournalDecision, JournalEntry, JournalOutcome, new_journal_id};
use crate::limits::action_budget;
use crate::model::{Bot, BotMode, BotStatus, SCREENSHOT_WIDTH};
use crate::paths::valid_bot_id;
use crate::policy::{
    ComputerCall, ComputerState, Decision, MAX_KEY_STEPS, RefuseReason, decide, effective_mode,
    grant_key, in_menu_bar, key_steps, needs_screen, opens_code,
};
use crate::store::to_snake;
use crate::supervisor::{ActiveTurn, PauseReason, TurnOutcome};

pub(crate) const NOT_HOME_THREAD: &str =
    "fondation-computer is only available in a bot's home thread.";
pub(crate) const NO_TURN: &str = "No turn is running for this bot.";
/// Longest local tool target (a shell command, a path) shown on an approval card.
const NATIVE_CARD_MAX: usize = 1000;

// ---- gateway ----

tokio::task_local! {
    /// What the call running in this task came to, for [`call_tool_reporting`]. Unset on a
    /// plain [`call_tool`]: nothing is reported then.
    static REPORT: Arc<CallReport>;
}

/// Filled by the chain while one call runs: the journal row as saved (also by `Drop`), the
/// helper reply that succeeded (kept only when `want_response`: the native path, so an MCP
/// call never copies its capture), the spent limit, and the redactor of journal targets and
/// card texts.
#[derive(Default)]
struct CallReport {
    redactor: Option<Redactor>,
    want_response: bool,
    inner: Mutex<Reported>,
}

#[derive(Default)]
struct Reported {
    row: Option<(JournalDecision, JournalOutcome)>,
    response: Option<HelperResponse>,
    limit_reached: Option<String>,
}

fn report(f: impl FnOnce(&mut Reported)) {
    let _ = REPORT.try_with(|r| f(&mut r.inner.lock()));
}

/// Whether the reporting call keeps the helper reply.
fn wants_response() -> bool {
    REPORT.try_with(|r| r.want_response).unwrap_or(false)
}

/// Card text masked with the reporting call's redactor, if any.
fn masked_text(text: String) -> String {
    REPORT
        .try_with(|r| match &r.redactor {
            Some(red) => red.redact(&text).into_owned(),
            None => text.clone(),
        })
        .unwrap_or(text)
}

/// Journal target masked with the reporting call's redactor, if any.
fn masked_target(target: &mut Value) {
    let _ = REPORT.try_with(|r| {
        if let Some(red) = &r.redactor {
            red.redact_json(target);
        }
    });
}

/// [`call_tool`], with what it came to: decision and outcome of its journal row, the helper
/// reply (native path only) or the model-facing error text, the spent limit, and the MCP
/// result itself. `native`: the call of a native turn, whose redactor masks journal targets
/// and card texts.
pub(crate) async fn call_tool_reporting(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    name: &str,
    args: &Value,
    native: Option<&NativeTurnRef>,
) -> GateOutcome {
    let report = Arc::new(CallReport {
        redactor: native.map(|n| n.redactor.clone()),
        want_response: native.is_some(),
        ..CallReport::default()
    });
    let mcp = REPORT
        .scope(report.clone(), call_tool(rt, bot, turn, name, args))
        .await;
    let got = std::mem::take(&mut *report.inner.lock());
    outcome_of(mcp, got)
}

fn outcome_of(mcp: Value, got: Reported) -> GateOutcome {
    // No row: the call was refused before the chain (unknown tool, no turn).
    let (decision, outcome) = got
        .row
        .unwrap_or((JournalDecision::Blocked, JournalOutcome::Error));
    let result = match got.response {
        Some(resp) if outcome == JournalOutcome::Ok => Ok(resp),
        _ => Err(mcp["content"][0]["text"]
            .as_str()
            .unwrap_or_default()
            .to_string()),
    };
    GateOutcome {
        decision,
        outcome,
        result,
        limit_reached: got.limit_reached,
        mcp,
    }
}

fn not_run(text: &str) -> GateOutcome {
    outcome_of(text_result(text, true), Reported::default())
}

/// One `fondation-computer` call in `thread_id`, the bot's home thread: the bot's running
/// turn in that thread runs it, through the same chain for the MCP server and the native
/// engine. A native call runs only in the turn of its own inbox entry: a reference kept from
/// an earlier turn never acts in a later one.
pub(crate) async fn call_in_thread(
    rt: &BotsRuntime,
    bot: &Bot,
    thread_id: &str,
    name: &str,
    args: &Value,
    native: Option<&NativeTurnRef>,
) -> GateOutcome {
    let turn = rt.supervisor.active_turn(&bot.id).filter(|t| {
        t.thread_id == thread_id
            && !t.cancel.is_cancelled()
            && native.is_none_or(|n| n.inbox_id == t.inbox_id)
    });
    match turn {
        Some(turn) => call_tool_reporting(rt, bot, &turn, name, args, native).await,
        None => not_run(NO_TURN),
    }
}

fn mode_rank(m: BotMode) -> u8 {
    match m {
        BotMode::Supervised => 0,
        BotMode::Auto => 1,
        BotMode::FullAccess => 2,
    }
}

/// A computer call of a native turn. The bot is read again, as the MCP server does, and its
/// mode is the narrower of the turn's and the current one. Results and journal targets are
/// masked with the turn's redactor.
pub async fn execute_computer_call(
    rt: &BotsRuntime,
    turn: &NativeTurnRef,
    tool: &str,
    args: Value,
) -> GateOutcome {
    let mut bot = match stored_turn_bot(rt, turn) {
        Ok(b) => b,
        Err(text) => return redacted(not_run(text), &turn.redactor),
    };
    if mode_rank(turn.bot.mode) < mode_rank(bot.mode) {
        bot.mode = turn.bot.mode;
    }
    let args = if args.is_object() { args } else { json!({}) };
    let out = call_in_thread(rt, &bot, &turn.thread_id, tool, &args, Some(turn)).await;
    redacted(out, &turn.redactor)
}

/// The bot of a native turn as stored now, still in the turn's home thread; else the
/// model-facing reason.
fn stored_turn_bot(rt: &BotsRuntime, turn: &NativeTurnRef) -> Result<Bot, &'static str> {
    match rt.store.get_bot(&turn.bot.id) {
        Ok(Some(b)) if b.home_thread_id == turn.thread_id => Ok(b),
        Ok(_) => Err(NOT_HOME_THREAD),
        Err(e) => {
            tracing::warn!(error = %e, "bot_lookup_failed");
            Err("The bot store is not available.")
        }
    }
}

/// The outcome with the key masked in every text: helper result, error text, MCP text parts.
fn redacted(mut out: GateOutcome, redactor: &Redactor) -> GateOutcome {
    if redactor.is_empty() {
        return out;
    }
    match &mut out.result {
        Ok(resp) => {
            if let Some(r) = resp.result.as_mut() {
                redactor.redact_json(r);
            }
        }
        Err(text) => *text = redactor.redact(text).into_owned(),
    }
    if let Some(parts) = out.mcp.get_mut("content").and_then(Value::as_array_mut) {
        for part in parts {
            if part["type"] == "text"
                && let Some(Value::String(t)) = part.get_mut("text")
            {
                *t = redactor.redact(t).into_owned();
            }
        }
    }
    out
}

/// The [`ToolGate`] of the native engine, over the daemon's bot runtime. The engines are built
/// before the runtime that holds them: the gate is created empty and [`install`]ed once the
/// runtime exists (until then it refuses every call and reads as stopped). The runtime then
/// holds the gate through its engines and the gate holds the runtime: both live as long as
/// the daemon.
///
/// [`install`]: SupervisorToolGate::install
#[derive(Default)]
pub struct SupervisorToolGate {
    rt: OnceLock<BotsRuntime>,
}

impl SupervisorToolGate {
    pub fn new() -> Self {
        Self::default()
    }

    #[cfg(test)]
    fn with_runtime(rt: BotsRuntime) -> Self {
        let gate = Self::new();
        gate.install(rt);
        gate
    }

    /// Sets the runtime once; later calls are ignored. The daemon's native engine holds this
    /// gate and the runtime holds the engine, so the two keep each other alive: an `Arc`
    /// cycle that lasts as long as the daemon (each test runtime leaks it).
    pub fn install(&self, rt: BotsRuntime) {
        let _ = self.rt.set(rt);
    }

    fn rt(&self) -> Option<&BotsRuntime> {
        self.rt.get()
    }
}

#[async_trait]
impl ToolGate for SupervisorToolGate {
    async fn computer(&self, turn: &NativeTurnRef, tool: &str, args: Value) -> GateOutcome {
        match self.rt() {
            Some(rt) => execute_computer_call(rt, turn, tool, args).await,
            None => not_run(HELPER_UNAVAILABLE_TEXT),
        }
    }

    async fn approve(&self, turn: &NativeTurnRef, tool: &str, target: &Value) -> JournalDecision {
        match self.rt() {
            Some(rt) => approve_native(rt, turn, tool, target).await,
            None => JournalDecision::Blocked,
        }
    }

    fn stopped(&self) -> bool {
        self.rt().is_none_or(|rt| rt.supervisor.is_stopped())
    }

    fn take_action(&self, turn: &NativeTurnRef) -> ActionGrant {
        match self.rt() {
            Some(rt) => take_native_action(rt, turn),
            None => ActionGrant::NoTurn,
        }
    }

    fn proactive(&self, turn: &NativeTurnRef, tool: &str, args: &Value) -> Result<String, String> {
        let Some(rt) = self.rt() else {
            return Err(HELPER_UNAVAILABLE_TEXT.into());
        };
        match crate::proactive::tools::call_text(rt, &turn.bot, tool, args) {
            (text, false) => Ok(text),
            (text, true) => Err(text),
        }
    }

    async fn local_data(
        &self,
        turn: &NativeTurnRef,
        tool: &str,
        args: &Value,
    ) -> Result<String, String> {
        let Some(rt) = self.rt() else {
            return Err(HELPER_UNAVAILABLE_TEXT.into());
        };
        match crate::local_data::call_text(rt, &turn.bot, tool, args).await {
            (text, false) => Ok(text),
            (text, true) => Err(text),
        }
    }

    fn current_bot(&self, turn: &NativeTurnRef) -> Option<Bot> {
        stored_turn_bot(self.rt()?, turn).ok()
    }

    async fn team(&self, turn: &NativeTurnRef, tool: &str, args: Value) -> (String, bool) {
        let Some(rt) = self.rt() else {
            return (HELPER_UNAVAILABLE_TEXT.to_string(), true);
        };
        // Same checks as a computer call of a native turn: the bot as stored now, in the
        // turn's home thread, and the live turn of this very inbox entry.
        let bot = match stored_turn_bot(rt, turn) {
            Ok(b) => b,
            Err(text) => return (text.to_string(), true),
        };
        let live = native_turn(rt, turn);
        let now = chrono::Utc::now().timestamp_millis();
        let v =
            crate::team::call_team_tool(&rt.team, &bot, live.as_deref(), tool, &args, now).await;
        let text = v["content"][0]["text"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        (text, v["isError"].as_bool().unwrap_or(true))
    }

    fn journal(&self, turn: &NativeTurnRef, entry: NativeJournal) {
        let Some(rt) = self.rt() else {
            tracing::warn!(bot_id = %turn.bot.id, "bot_journal_write_failed");
            return;
        };
        let mut target = entry.target;
        turn.redactor.redact_json(&mut target);
        write_entry(
            rt,
            JournalEntry {
                id: new_journal_id(),
                bot_id: turn.bot.id.clone(),
                inbox_id: turn.inbox_id.clone(),
                tool: entry.tool,
                target,
                decision: entry.decision,
                outcome: entry.outcome,
                duration_ms: entry.duration_ms,
                thumb_path: None,
                created_at: chrono::Utc::now().timestamp_millis(),
            },
        );
    }
}

/// The running turn of a native reference: same thread, same inbox entry, not cancelled.
fn native_turn(rt: &BotsRuntime, nt: &NativeTurnRef) -> Option<Arc<ActiveTurn>> {
    rt.supervisor.active_turn(&nt.bot.id).filter(|t| {
        t.thread_id == nt.thread_id && t.inbox_id == nt.inbox_id && !t.cancel.is_cancelled()
    })
}

/// One local tool action against the turn's budget (shared with computer actions). Once it is
/// spent, the turn ends with `LimitReached`, as for a computer action.
fn take_native_action(rt: &BotsRuntime, nt: &NativeTurnRef) -> ActionGrant {
    if rt.supervisor.is_stopped() {
        return ActionGrant::NoTurn;
    }
    let Some(turn) = native_turn(rt, nt) else {
        return ActionGrant::NoTurn;
    };
    let limits = match rt.store.get_bot(&nt.bot.id) {
        Ok(Some(b)) => b.limits,
        _ => return ActionGrant::NoTurn,
    };
    let mut n = turn.actions.load(Ordering::SeqCst);
    let counted = loop {
        if action_budget(&limits, n).is_err() {
            break Err(n);
        }
        match turn
            .actions
            .compare_exchange(n, n + 1, Ordering::SeqCst, Ordering::SeqCst)
        {
            Ok(_) => break Ok(()),
            Err(now) => n = now,
        }
    };
    match counted {
        Ok(_) => ActionGrant::Granted,
        Err(n) => {
            let which = match action_budget(&limits, n) {
                Err(RefuseReason::LimitReached(w)) => w,
                _ => "max_actions_per_turn".to_string(),
            };
            rt.supervisor
                .end_turn(&nt.bot.id, TurnOutcome::LimitReached(which.clone()));
            ActionGrant::LimitReached(which)
        }
    }
}

/// Grant key of an "allow for the session" answer to a local tool card: tool and target.
fn native_grant_key(tool: &str, target: &Value) -> String {
    format!("native|{tool}|{target}")
}

/// Card detail of a local tool call: the command and its folder, or the path.
fn native_detail(tool: &str, target: &Value) -> String {
    let s = |k: &str| target.get(k).and_then(Value::as_str).map(str::to_string);
    let text = match (tool, s("command"), s("cwd"), s("path")) {
        ("shell", Some(cmd), Some(cwd), _) => format!("Run in {cwd}: {cmd}"),
        ("shell", Some(cmd), None, _) => format!("Run: {cmd}"),
        ("write_file", _, _, Some(p)) => format!("Write {p}"),
        ("read_file", _, _, Some(p)) => format!("Read {p}"),
        _ => target.to_string(),
    };
    clip_to(&text, NATIVE_CARD_MAX)
}

/// Approval card of a local tool call (SPEC section 4.1), the same card and wait as a
/// computer action: the waiter is registered before the card opens, the turn clock pauses and
/// the status reads `waiting_approval` before it shows, the answer is acked as user input.
async fn approve_native(
    rt: &BotsRuntime,
    nt: &NativeTurnRef,
    tool: &str,
    target: &Value,
) -> JournalDecision {
    let mut target = target.clone();
    nt.redactor.redact_json(&mut target);
    if rt.supervisor.is_stopped() {
        return JournalDecision::Blocked;
    }
    let Some(turn) = native_turn(rt, nt) else {
        return JournalDecision::Blocked;
    };
    let key = native_grant_key(tool, &target);
    if turn.grants.lock().contains(&key) {
        return JournalDecision::ApprovedSession;
    }
    let bot = match rt.store.get_bot(&nt.bot.id) {
        Ok(Some(b)) => b,
        _ => return JournalDecision::Blocked,
    };
    let request_id = rt.approvals.new_request_id();
    let pending = rt.approvals.register(&bot.id, &turn.thread_id, &request_id);
    let card = CardRequest {
        bot_id: bot.id.clone(),
        bot_name: bot.name.clone(),
        thread_id: turn.thread_id.clone(),
        request_id: request_id.clone(),
        title: format!("{tool} on this {}", fondation_platform::host_word!()),
        detail: native_detail(tool, &target),
        preview_path: None,
        preview_target: None,
    };
    let timeout_secs = bot.policy.approval_timeout_secs;
    let mut decision = JournalDecision::Blocked;
    let Ok(answer) =
        wait_card_answer(rt, &bot, &turn, &card, pending, timeout_secs, &mut decision).await
    else {
        return JournalDecision::Blocked;
    };
    match answer {
        CardAnswer::Once => JournalDecision::ApprovedOnce,
        CardAnswer::Session => {
            turn.grants.lock().insert(key);
            JournalDecision::ApprovedSession
        }
        CardAnswer::Deny => JournalDecision::Denied,
        CardAnswer::Timeout => {
            rt.host
                .close_card(&turn.thread_id, &request_id, CardAnswer::Timeout);
            JournalDecision::Timeout
        }
        CardAnswer::Stopped => {
            rt.host
                .close_card(&turn.thread_id, &request_id, CardAnswer::Stopped);
            JournalDecision::Blocked
        }
    }
}

/// Appends a journal entry, publishes `BotEvent::Journal` and logs `bot_tool_call` (no
/// target, no result, no capture in the log).
fn write_entry(rt: &BotsRuntime, entry: JournalEntry) {
    let decision = to_snake(&entry.decision).unwrap_or_default();
    let outcome = to_snake(&entry.outcome).unwrap_or_default();
    tracing::info!(
        bot_id = %entry.bot_id,
        tool = %entry.tool,
        decision = %decision,
        outcome = %outcome,
        duration_ms = entry.duration_ms,
        "bot_tool_call"
    );
    let bot_id = entry.bot_id.clone();
    match rt.store.append_journal(&entry) {
        Ok(()) => rt.host.publish(BotEvent::Journal { bot_id, entry }),
        Err(e) => tracing::warn!(bot_id = %bot_id, error = %e, "bot_journal_write_failed"),
    }
}

// ---- the chain (moved from `mcp.rs`) ----

pub(crate) const STOPPED_TEXT: &str =
    "stopped: All bots are stopped. Do not retry; end the turn with your report.";
pub(crate) const SCREEN_LOCKED_TEXT: &str = "screen_locked: The Mac is locked, so GUI tools cannot run. \
    Go on with other tools and list the GUI steps you could not do in your report.";
pub(crate) const TOOK_CONTROL_TEXT: &str = "user_took_control: The user took control of the Mac. \
    Do not use GUI tools until the turn resumes.";
/// Name of a lease holder that no longer exists (deleted meanwhile).
pub(crate) const SOMEONE_ELSE: &str = "Another bot";
pub(crate) const HELPER_UNAVAILABLE_TEXT: &str =
    "helper_unavailable: Fondation Computer Helper is not responding.";
pub(crate) const SESSION_KEY_TEXT: &str = "key_refused: This shortcut logs out, locks, restarts or shuts \
down the Mac. Bots never send it, in any mode.";
pub(crate) const CAPTURE_KEY_TEXT: &str = "key_refused: Screenshot shortcuts save captures outside \
Fondation, apps the user keeps out of captures included. Use the screenshot tool instead.";
pub(crate) const DENIED_TEXT: &str = "The user denied this action.";
pub(crate) const CARD_FAILED_TEXT: &str =
    "The approval card could not be shown: the action was not performed.";
pub(crate) const TARGET_CHANGED_TEXT: &str = "target_changed: The app or field this action targets \
    changed since it was checked, so it stopped. Take a new screenshot, then try again. Put an \
    app switch (such as cmd+tab or cmd+space) in its own key call.";

/// Longest model-given string kept in a target or shown on a card (`path` excepted: it is
/// canonical and its end matters).
pub(crate) const TARGET_STRING_MAX: usize = 80;
/// Actions that act on an element or the focused one: a password field there forces a card.
pub(crate) const SECURE_FIELD_TOOLS: [&str; 5] =
    ["type", "key", "ax_set_value", "ax_press", "drag"];
/// Actions the helper runs in steps: before each one it checks that the active app is still
/// the one judged (`expectPid`, `expectApp`, and for pointer tools `expectApps`).
pub(crate) const EXPECT_TOOLS: [&str; 4] = ["click", "drag", "type", "key"];
/// Argument keys only the daemon sets: dropped from the model's arguments.
pub(crate) const EXPECT_KEYS: [&str; 3] = ["expectPid", "expectApp", "expectApps"];
/// Longest step of a `key` sequence (`ctrl+option+shift+cmd+forwarddelete` fits).
pub(crate) const KEY_STEP_MAX: usize = 40;
/// Longest `keys` kept in a journal target or shown on a card: a whole valid sequence.
pub(crate) const KEYS_MAX: usize = MAX_KEY_STEPS * (KEY_STEP_MAX + 1);

/// Role the helper reports for a password field (element or focused element).
pub(crate) const SECURE_FIELD_ROLE: &str = "AXSecureTextField";
/// Half the side of the square drawn around a point on the card preview, in capture pixels.
pub(crate) const PREVIEW_HALF_SIDE: f64 = 20.0;

/// Kept by [`sanitize_target`] when they hold a string, number or boolean.
/// The role never comes from the model: only from `inspect`.
pub(crate) const TARGET_KEYS: [&str; 13] = [
    "app",
    "elementId",
    "title",
    "x",
    "y",
    "fromX",
    "fromY",
    "toX",
    "toY",
    "bundleId",
    "path",
    "keys",
    "windowId",
];

/// Model-facing text of an unanswered card, the timeout in whole minutes (rounded up).
pub(crate) fn timeout_text(secs: u64) -> String {
    let n = secs.div_ceil(60).max(1);
    let unit = if n == 1 { "minute" } else { "minutes" };
    format!("No answer within {n} {unit}: the action was not performed.")
}

pub(crate) fn text_result(text: impl Into<String>, is_error: bool) -> Value {
    json!({ "content": [{ "type": "text", "text": text.into() }], "isError": is_error })
}

pub(crate) fn screen_busy_text(holder: &str) -> String {
    format!(
        "screen_busy: {holder} is using the screen. Continue with work that does not need the \
         screen, or end your turn and try later."
    )
}

/// Runs one tool for the bot's running turn and returns the MCP `tools/call` result.
///
/// A GUI tool first takes the screen lease: while another bot holds it, the call is journaled
/// `screen_busy` and refused at once, before policy, card or helper. A turn on a webhook entry
/// is policed with its mode lowered to Supervised (`effective_mode`).
pub async fn call_tool(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    name: &str,
    args: &Value,
) -> Value {
    let Some(spec) = computer_tool_specs().into_iter().find(|s| s.name == name) else {
        return text_result(format!("Unknown tool: {name}"), true);
    };
    if needs_screen(spec.name)
        && let Err(holder) = rt.supervisor.take_screen(turn)
    {
        let row = CallRow::arm(
            rt,
            bot,
            turn,
            spec.name,
            sanitize_target(spec.name, args, None),
            JournalDecision::Blocked,
            Instant::now(),
        );
        let busy = NotRun::screen_busy(rt, &holder);
        row.save(busy.decision, busy.outcome);
        return text_result(busy.text, true);
    }
    // Never capture with a stale never-capture list: the helper must hold this turn's list.
    if needs_screen(spec.name) && !rt.supervisor.never_capture_ready(turn).await {
        let row = CallRow::arm(
            rt,
            bot,
            turn,
            spec.name,
            sanitize_target(spec.name, args, None),
            JournalDecision::Blocked,
            Instant::now(),
        );
        let down = HelperError::HelperUnavailable("never_capture list not delivered".into());
        let (outcome, text) = helper_failure(rt, bot, None, &down).await;
        row.save(JournalDecision::Blocked, outcome);
        return text_result(text, true);
    }
    let mode = effective_mode(bot.mode, turn.origin);
    let clamped;
    let bot = if mode == bot.mode {
        bot
    } else {
        clamped = Bot {
            mode,
            ..bot.clone()
        };
        &clamped
    };
    if spec.is_action {
        return run_action(rt, bot, turn, spec.name, args).await;
    }
    run_read(rt, bot, turn, spec.name, args).await
}

pub(crate) fn computer_state(rt: &BotsRuntime, turn: &ActiveTurn) -> ComputerState {
    ComputerState {
        stopped: rt.supervisor.is_stopped(),
        screen_locked: rt.supervisor.screen_locked_for(turn),
        user_active: rt.supervisor.user_active(turn),
        session_grants: turn.grants.lock().clone(),
    }
}

pub(crate) async fn run_read(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    tool: &'static str,
    args: &Value,
) -> Value {
    let started = Instant::now();
    let target = sanitize_target(tool, args, None);
    let row = CallRow::arm(rt, bot, turn, tool, target, JournalDecision::Auto, started);
    let call = ComputerCall {
        tool: tool.to_string(),
        args: args.clone(),
        target_app: None,
        target_is_secure_field: false,
        touched_apps: Vec::new(),
        in_menu_bar: false,
    };
    match decide(bot, &call, &computer_state(rt, turn)) {
        Decision::Execute => {}
        Decision::Refuse(reason) => {
            let (outcome, text) = refusal(&reason);
            row.save(JournalDecision::Blocked, outcome);
            return text_result(text, true);
        }
        Decision::AskCard => {
            // Reads never need a card; fail closed if the policy ever says so.
            row.save(JournalDecision::Blocked, JournalOutcome::Error);
            return text_result(format!("{tool} needs an approval card."), true);
        }
    }
    // `app_list` never waits on the screen, but window titles of an app just added to the
    // never-capture list must not leak: without a confirmed list, titles are left out.
    let titles_ok = tool != "app_list" || rt.supervisor.never_capture_ready(turn).await;
    let req = HelperRequest {
        id: uuid::Uuid::new_v4().to_string(),
        token: String::new(),
        tool: tool.to_string(),
        args: with_defaults(tool, args),
        // The turn's workspace: a VM bot's tools run in its VM (P4).
        workspace: turn.workspace.clone(),
    };
    match call_in_turn(rt, turn, req).await {
        None => row.stopped(),
        Some(Ok(mut resp)) => {
            rt.supervisor.helper_ok(&bot.id);
            if !titles_ok && let Some(result) = resp.result.as_mut() {
                drop_window_titles(result);
            }
            succeeded(row, resp).await
        }
        Some(Err(e)) => {
            let (outcome, text) = helper_failure(rt, bot, Some(turn), &e).await;
            let decision = row.decision;
            row.save(decision, outcome);
            text_result(text, true)
        }
    }
}

/// The helper call of a running turn, raced against the turn's cancellation. `None` when the
/// turn was cancelled first, or when the reply came back after a global stop or a cancel: such
/// a reply is never used (the caller journals `stopped`).
pub(crate) async fn call_in_turn(
    rt: &BotsRuntime,
    turn: &ActiveTurn,
    req: HelperRequest,
) -> Option<Result<HelperResponse, HelperError>> {
    let reply = tokio::select! {
        biased;
        () = turn.cancel.cancelled() => return None,
        r = rt.helper.call(req) => r,
    };
    let late = rt.supervisor.is_stopped() || turn.cancel.is_cancelled();
    match reply {
        Ok(_) if late => None,
        other => Some(other),
    }
}

/// The journal row of one computer call, armed when the call starts. Every path settles it
/// once with `save` (or `stopped`, or `succeeded`). If the call's future is dropped first (the
/// MCP request went away, as when a stop ends the agent's session), `Drop` journals the call
/// `stopped` with the target and decision known at that point: during the inspect or the card
/// wait the decision is `blocked` (as for a stop during the card wait), during the helper call
/// it is the decision taken. Every tool call leaves exactly one row.
pub(crate) struct CallRow<'a> {
    rt: &'a BotsRuntime,
    bot: &'a Bot,
    turn: &'a ActiveTurn,
    tool: &'static str,
    started: Instant,
    id: String,
    target: Value,
    decision: JournalDecision,
    /// Thumbnail being written for this row: removed if the row ends up `stopped` by a drop.
    thumb: Option<String>,
    armed: bool,
}

impl<'a> CallRow<'a> {
    fn arm(
        rt: &'a BotsRuntime,
        bot: &'a Bot,
        turn: &'a ActiveTurn,
        tool: &'static str,
        target: Value,
        decision: JournalDecision,
        started: Instant,
    ) -> Self {
        Self {
            rt,
            bot,
            turn,
            tool,
            started,
            id: new_journal_id(),
            target,
            decision,
            thumb: None,
            armed: true,
        }
    }

    fn record(&mut self, decision: JournalDecision, outcome: JournalOutcome) -> Record {
        Record {
            id: std::mem::take(&mut self.id),
            tool: self.tool,
            target: std::mem::take(&mut self.target),
            decision,
            outcome,
            duration_ms: u64::try_from(self.started.elapsed().as_millis()).unwrap_or(u64::MAX),
        }
    }

    /// Settles the row: one journal entry, nothing more on drop.
    fn save(self, decision: JournalDecision, outcome: JournalOutcome) {
        self.save_with(decision, outcome, None, None);
    }

    fn save_with(
        mut self,
        decision: JournalDecision,
        outcome: JournalOutcome,
        duration_ms: Option<u64>,
        thumb_path: Option<String>,
    ) {
        self.armed = false;
        self.thumb = None;
        report(|r| r.row = Some((decision, outcome)));
        let mut rec = self.record(decision, outcome);
        if let Some(ms) = duration_ms {
            rec.duration_ms = ms;
        }
        rec.save(self.rt, self.bot, self.turn, thumb_path);
    }

    /// The call was cut or outlived by a stop: journaled `stopped`, the stop text for the model.
    fn stopped(self) -> Value {
        let decision = self.decision;
        self.save(decision, JournalOutcome::Stopped);
        text_result(STOPPED_TEXT, true)
    }
}

impl Drop for CallRow<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        remove_preview(self.thumb.take().as_deref());
        let decision = self.decision;
        report(|r| r.row = Some((decision, JournalOutcome::Stopped)));
        let rec = self.record(decision, JournalOutcome::Stopped);
        rec.save(self.rt, self.bot, self.turn, None);
    }
}

/// A helper call that worked: capture kept for the Screen tab, thumbnail, journal entry.
pub(crate) async fn succeeded(mut row: CallRow<'_>, resp: HelperResponse) -> Value {
    let (rt, bot) = (row.rt, row.bot);
    if wants_response() {
        report(|r| r.response = Some(resp.clone()));
    }
    let capture = resp
        .screenshot_jpeg_b64
        .and_then(|b64| decode_jpeg(&b64, bot).map(|bytes| (b64, bytes)));
    let thumb = resp.thumb_jpeg_b64.and_then(|b64| decode_jpeg(&b64, bot));
    let thumb_path = match thumb {
        Some(bytes) => {
            let name = format!("{}.jpg", row.id);
            // Known before the write: a drop mid-write still removes the file.
            row.thumb = Some(
                rt.paths
                    .journal_dir(&bot.id)
                    .join(&name)
                    .to_string_lossy()
                    .into_owned(),
            );
            write_journal_file(rt, bot, &name, &bytes).await
        }
        None => None,
    };
    let result_text = resp.result.unwrap_or_else(|| json!({})).to_string();
    let mut content = vec![json!({ "type": "text", "text": result_text })];
    if let Some((b64, bytes)) = capture {
        rt.screens.set(&bot.id, bytes);
        content.push(json!({ "type": "image", "data": b64, "mimeType": "image/jpeg" }));
    }
    let decision = row.decision;
    row.save_with(decision, JournalOutcome::Ok, resp.duration_ms, thumb_path);
    json!({ "content": content, "isError": false })
}

/// `app_list` result without any window title (`apps[].windows[].title`).
pub(crate) fn drop_window_titles(result: &mut Value) {
    let apps = result.get_mut("apps").and_then(Value::as_array_mut);
    for app in apps.into_iter().flatten() {
        let windows = app.get_mut("windows").and_then(Value::as_array_mut);
        for w in windows.into_iter().flatten() {
            if let Some(w) = w.as_object_mut() {
                w.remove("title");
            }
        }
    }
}

/// Fills the defaults the helper should not have to guess (`screenshot` width).
pub(crate) fn with_defaults(tool: &str, args: &Value) -> Value {
    let mut out = args.clone();
    if tool == "screenshot"
        && let Some(map) = out.as_object_mut()
        && map.get("width").is_none_or(Value::is_null)
    {
        map.insert("width".into(), json!(SCREENSHOT_WIDTH));
    }
    out
}

pub(crate) fn decode_jpeg(b64: &str, bot: &Bot) -> Option<Vec<u8>> {
    match B64.decode(b64) {
        Ok(bytes) if !bytes.is_empty() => Some(bytes),
        _ => {
            tracing::warn!(bot_id = %bot.id, "bot_capture_undecodable");
            None
        }
    }
}

/// Writes `journal/<name>` (owner only): an entry thumbnail or a card preview. `None` when
/// it cannot be written.
pub(crate) async fn write_journal_file(
    rt: &BotsRuntime,
    bot: &Bot,
    name: &str,
    jpeg: &[u8],
) -> Option<String> {
    if !valid_bot_id(&bot.id) {
        return None;
    }
    let dir = rt.paths.journal_dir(&bot.id);
    let path = dir.join(name);
    let write = async {
        tokio::fs::create_dir_all(&dir).await?;
        let mut opts = tokio::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        // Windows: the journal folder's owner-only ACL is inherited (`BotPaths::ensure`).
        #[cfg(unix)]
        opts.mode(0o600);
        let mut f = opts.open(&path).await?;
        tokio::io::AsyncWriteExt::write_all(&mut f, jpeg).await?;
        // A tokio file hands writes to a background thread: without the flush, the path can
        // be journaled (and read) before the bytes are on disk.
        tokio::io::AsyncWriteExt::flush(&mut f).await
    };
    match write.await {
        Ok(()) => Some(path.to_string_lossy().into_owned()),
        Err(e) => {
            tracing::warn!(bot_id = %bot.id, error = %e, "bot_thumb_write_failed");
            None
        }
    }
}

// ---- actions ----

/// Why an action did not reach the helper: its journal row and the model-facing text.
pub(crate) struct NotRun {
    decision: JournalDecision,
    outcome: JournalOutcome,
    text: String,
}

impl NotRun {
    fn new(decision: JournalDecision, outcome: JournalOutcome, text: impl Into<String>) -> Self {
        Self {
            decision,
            outcome,
            text: text.into(),
        }
    }

    fn refused(reason: &RefuseReason) -> Self {
        let (outcome, text) = refusal(reason);
        Self::new(JournalDecision::Blocked, outcome, text)
    }

    /// Another bot (`holder`, its id) holds the screen lease.
    fn screen_busy(rt: &BotsRuntime, holder: &str) -> Self {
        let name = match rt.store.get_bot(holder) {
            Ok(Some(b)) => b.name,
            _ => SOMEONE_ELSE.to_string(),
        };
        Self::new(
            JournalDecision::Blocked,
            JournalOutcome::ScreenBusy,
            screen_busy_text(&name),
        )
    }
}

/// SPEC section 4: target from the helper, budget, policy, card, helper call, journal.
pub(crate) async fn run_action(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    tool: &'static str,
    raw_args: &Value,
) -> Value {
    let started = Instant::now();
    let target = sanitize_target(tool, raw_args, None);
    // Not authorized yet: a drop before the decision journals `blocked`.
    let mut row = CallRow::arm(
        rt,
        bot,
        turn,
        tool,
        target,
        JournalDecision::Blocked,
        started,
    );
    // `app_open` of a path: canonicalized once, and that same value is inspected, judged,
    // granted and sent to the helper (no swap between the check and the open).
    let args = match checked_args(tool, raw_args) {
        Ok(a) => a,
        Err(text) => {
            row.save(JournalDecision::Blocked, JournalOutcome::Error);
            return text_result(text, true);
        }
    };
    row.target = sanitize_target(tool, &args, None);
    if let Some(reason) = protection(rt, turn) {
        let not_run = NotRun::refused(&reason);
        row.save(not_run.decision, not_run.outcome);
        return text_result(not_run.text, true);
    }
    let info = match inspect_in_turn(rt, turn, tool, &args).await {
        None => return row.stopped(),
        Some(Ok(i)) => i,
        Some(Err(e)) => {
            let (outcome, text) = helper_failure(rt, bot, Some(turn), &e).await;
            row.save(JournalDecision::Blocked, outcome);
            return text_result(text, true);
        }
    };
    let call = judged_call(tool, &args, &info);
    row.target = action_target(&call, &info);
    let target = row.target.clone();
    let info = match authorize(rt, bot, turn, &call, &info, &target, &mut row.decision).await {
        Ok((d, fresh)) => {
            row.decision = d;
            fresh
        }
        Err(not_run) => {
            row.save(not_run.decision, not_run.outcome);
            return text_result(not_run.text, true);
        }
    };
    let req = HelperRequest {
        id: uuid::Uuid::new_v4().to_string(),
        token: String::new(),
        tool: tool.to_string(),
        args: with_expectation(bot, &call, &info, args),
        workspace: turn.workspace.clone(),
    };
    match call_in_turn(rt, turn, req).await {
        None => row.stopped(),
        Some(Ok(resp)) => {
            turn.actions.fetch_add(1, Ordering::SeqCst);
            rt.supervisor.helper_ok(&bot.id);
            succeeded(row, resp).await
        }
        Some(Err(e)) => {
            let (outcome, text) = helper_failure(rt, bot, Some(turn), &e).await;
            // The helper stopped before a step: the active app was not the one judged.
            let decision = if matches!(e, HelperError::TargetChanged(_)) {
                JournalDecision::Blocked
            } else {
                row.decision
            };
            row.save(decision, outcome);
            text_result(text, true)
        }
    }
}

/// `inspect`, raced against the turn's cancellation (`None`: cancelled first).
pub(crate) async fn inspect_in_turn(
    rt: &BotsRuntime,
    turn: &ActiveTurn,
    tool: &str,
    args: &Value,
) -> Option<Result<InspectResult, HelperError>> {
    let args = inspect_args(args);
    tokio::select! {
        biased;
        () = turn.cancel.cancelled() => None,
        r = inspect_in(rt.helper.as_ref(), &turn.workspace, tool, &args) => Some(r),
    }
}

/// The call the policy judges, from what the helper resolved (never from the model's `app`).
/// A password field forces a card for the element and focus tools, and so does a focus (or,
/// for `ax_press` and `ax_set_value`, an element role) the helper could not read. The apps
/// owning the windows under the points of `click`, `scroll` and `drag` are judged too; a
/// missing owner list counts as unknown owners.
pub(crate) fn judged_call(tool: &str, args: &Value, info: &InspectResult) -> ComputerCall {
    let secure_role = [&info.element_role, &info.focused_role]
        .iter()
        .any(|r| r.as_deref() == Some(SECURE_FIELD_ROLE));
    let focus_unknown = info.focus_known != Some(true);
    let element_unknown =
        matches!(tool, "ax_press" | "ax_set_value") && info.element_role.is_none();
    let points = match tool {
        "click" | "scroll" => 1,
        "drag" => 2,
        _ => 0,
    };
    let touched_apps = match &info.point_apps {
        _ if points == 0 => Vec::new(),
        Some(apps) if apps.len() == points => apps.clone(),
        _ => vec![None],
    };
    ComputerCall {
        tool: tool.to_string(),
        args: args.clone(),
        target_app: resolved_target_app(tool, args, info),
        target_is_secure_field: SECURE_FIELD_TOOLS.contains(&tool)
            && (secure_role || focus_unknown || element_unknown),
        touched_apps,
        in_menu_bar: in_menu_bar(info.menu_bar, info.element_role.as_deref()),
    }
}

/// What a card approves: the judged app, password flag, touched windows, menu bar flag and
/// whether `app_open` runs code, read when the card opens. After the answer it must be the
/// same.
#[derive(Debug, PartialEq)]
pub(crate) struct Judgment {
    target_app: Option<String>,
    secure: bool,
    touched_apps: Vec<Option<String>>,
    in_menu_bar: bool,
    opens_code: bool,
}

impl Judgment {
    fn of(call: &ComputerCall) -> Self {
        Self {
            target_app: call.target_app.clone(),
            secure: call.target_is_secure_field,
            touched_apps: call.touched_apps.clone(),
            in_menu_bar: call.in_menu_bar,
            opens_code: opens_code(call),
        }
    }
}

/// The arguments sent to the helper. Outside Full access, `click`, `drag`, `type` and `key`
/// carry the judged app (`expectApp`, `expectPid`; for pointer tools the judged window owners
/// in `expectApps`): the helper checks it before each step and answers `target_changed`
/// otherwise. Model-given values for these keys are always dropped.
pub(crate) fn with_expectation(
    bot: &Bot,
    call: &ComputerCall,
    info: &InspectResult,
    args: Value,
) -> Value {
    let mut args = args;
    let Some(map) = args.as_object_mut() else {
        return args;
    };
    for key in EXPECT_KEYS {
        map.remove(key);
    }
    if bot.mode == BotMode::FullAccess || !EXPECT_TOOLS.contains(&call.tool.as_str()) {
        return args;
    }
    if let Some(app) = &call.target_app {
        map.insert("expectApp".into(), json!(app));
    }
    if let Some(pid) = info.frontmost_pid {
        map.insert("expectPid".into(), json!(pid));
    }
    let owners: Vec<&str> = call
        .touched_apps
        .iter()
        .filter_map(|a| a.as_deref())
        .collect();
    if !owners.is_empty() {
        map.insert("expectApps".into(), json!(owners));
    }
    args
}

/// Budget, global protections and policy, then the card when the policy asks for one.
/// `Ok` carries the journal decision of an action that may run now and the inspect result
/// it was last judged on. `decision` is the call's journal decision, set as soon as the user
/// answers (a drop after that journals the answer).
pub(crate) async fn authorize(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    call: &ComputerCall,
    info: &InspectResult,
    target: &Value,
    decision: &mut JournalDecision,
) -> Result<(JournalDecision, InspectResult), NotRun> {
    within_budget(rt, bot, turn)?;
    match decide(bot, call, &computer_state(rt, turn)) {
        Decision::Refuse(reason) => Err(NotRun::refused(&reason)),
        Decision::Execute => {
            // Allowed only thanks to an "Allow for the session" grant of this turn?
            let bare = ComputerState::default();
            let d = if decide(bot, call, &bare) == Decision::Execute {
                JournalDecision::Auto
            } else {
                JournalDecision::ApprovedSession
            };
            Ok((d, info.clone()))
        }
        Decision::AskCard => {
            let judged = Judgment::of(call);
            let approved = ask_card(rt, bot, turn, call, info, target, decision).await?;
            // The world may have changed during the wait: the screen lease (a pause frees it,
            // another bot may have taken it), budget, stop, lock, takeover. The lease comes
            // first: a pause landing after the take frees it and still refuses through
            // `protection`, so no action runs without the lease.
            if let Err(holder) = rt.supervisor.take_screen(turn) {
                return Err(NotRun::screen_busy(rt, &holder));
            }
            within_budget(rt, bot, turn)?;
            if let Some(reason) = protection(rt, turn) {
                return Err(NotRun::refused(&reason));
            }
            let fresh = rejudge(rt, bot, turn, call, &judged).await?;
            Ok((approved, fresh))
        }
    }
}

/// The target is inspected and judged again after an approved card: the user may have
/// switched apps or focused a password field during the wait (answering from the iPhone,
/// say). Anything else than what the card showed refuses with `target_changed`.
pub(crate) async fn rejudge(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    approved: &ComputerCall,
    judged: &Judgment,
) -> Result<InspectResult, NotRun> {
    let info = match inspect_in_turn(rt, turn, &approved.tool, &approved.args).await {
        None => return Err(NotRun::refused(&RefuseReason::Stopped)),
        Some(Ok(i)) => i,
        Some(Err(e)) => {
            let (outcome, text) = helper_failure(rt, bot, Some(turn), &e).await;
            return Err(NotRun::new(JournalDecision::Blocked, outcome, text));
        }
    };
    let now = judged_call(&approved.tool, &approved.args, &info);
    if Judgment::of(&now) != *judged {
        return Err(NotRun::new(
            JournalDecision::Blocked,
            JournalOutcome::Error,
            TARGET_CHANGED_TEXT,
        ));
    }
    if let Decision::Refuse(reason) = decide(bot, &now, &computer_state(rt, turn)) {
        return Err(NotRun::refused(&reason));
    }
    Ok(info)
}

/// Action budget of the turn; once spent, the turn ends with `LimitReached`.
pub(crate) fn within_budget(rt: &BotsRuntime, bot: &Bot, turn: &ActiveTurn) -> Result<(), NotRun> {
    match action_budget(&bot.limits, turn.actions.load(Ordering::SeqCst)) {
        Ok(()) => Ok(()),
        Err(reason) => {
            if let RefuseReason::LimitReached(which) = &reason {
                report(|r| r.limit_reached = Some(which.clone()));
                rt.supervisor
                    .end_turn(&bot.id, TurnOutcome::LimitReached(which.clone()));
            }
            Err(NotRun::refused(&reason))
        }
    }
}

/// Global protections, checked again after a card wait (a cancelled turn counts as stopped).
pub(crate) fn protection(rt: &BotsRuntime, turn: &ActiveTurn) -> Option<RefuseReason> {
    if rt.supervisor.is_stopped() || turn.cancel.is_cancelled() {
        Some(RefuseReason::Stopped)
    } else if rt.supervisor.screen_locked_for(turn) {
        Some(RefuseReason::ScreenLocked)
    } else if rt.supervisor.user_active(turn) {
        Some(RefuseReason::UserTookControl)
    } else {
        None
    }
}

/// While it lives, the turn clock is paused and the turn counts one card wait (the user's
/// own input is not a takeover for this call). On drop: the clock runs again, the wait is no
/// longer counted, and a card still waiting (the request was dropped mid-wait) is closed as
/// `Stopped`.
pub(crate) struct CardWait<'a> {
    rt: &'a BotsRuntime,
    turn: &'a ActiveTurn,
    request_id: &'a str,
    answered: bool,
}

impl<'a> CardWait<'a> {
    fn start(rt: &'a BotsRuntime, turn: &'a ActiveTurn, request_id: &'a str) -> Self {
        turn.clock.pause();
        turn.card_waits.fetch_add(1, Ordering::SeqCst);
        Self {
            rt,
            turn,
            request_id,
            answered: false,
        }
    }
}

/// The card preview file, deleted on drop: it lives only while its card is open, whatever
/// ends the card (answer, timeout, stop, failed open, request dropped, even mid-write).
pub(crate) struct PreviewFile(pub(crate) Option<std::path::PathBuf>);

impl Drop for PreviewFile {
    fn drop(&mut self) {
        if let Some(p) = &self.0 {
            remove_preview(p.to_str());
        }
    }
}

impl Drop for CardWait<'_> {
    fn drop(&mut self) {
        self.turn.clock.resume();
        self.turn.card_waits.fetch_sub(1, Ordering::SeqCst);
        if !self.answered {
            self.rt
                .host
                .close_card(&self.turn.thread_id, self.request_id, CardAnswer::Stopped);
        }
    }
}

/// A card preview is a full capture: it lives only while its card is open.
pub(crate) fn remove_preview(path: Option<&str>) {
    if let Some(p) = path
        && let Err(e) = std::fs::remove_file(p)
        && e.kind() != std::io::ErrorKind::NotFound
    {
        tracing::warn!(error = %e, "bot_card_preview_remove_failed");
    }
}

/// The card could not be shown (`open_card` failed): it was closed as `Stopped`.
pub(crate) struct CardNotShown;

/// Shows `card` and waits for its answer, for a computer action and a local tool alike. The
/// waiter (`pending`) is registered before the card opens, so an early answer is not lost.
/// `decision` is set as soon as the user answers (a drop after that journals the answer).
/// Back to `working` unless the answer is `Stopped`.
pub(crate) async fn wait_card_answer(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    card: &CardRequest,
    pending: PendingCard,
    timeout_secs: u64,
    decision: &mut JournalDecision,
) -> Result<CardAnswer, CardNotShown> {
    // The wait starts and the status reads `waiting_approval` before the card shows: no
    // client sees an open card on a working bot, and no input after the card appears falls
    // outside the wait. A blocked, paused or stopped bot keeps its status (and reason).
    let answer = {
        let mut wait = CardWait::start(rt, turn, &card.request_id);
        let current = rt.store.get_bot(&bot.id).ok().flatten().map(|b| b.status);
        if !matches!(
            current,
            Some(BotStatus::Blocked | BotStatus::Paused | BotStatus::Stopped)
        ) {
            rt.supervisor
                .set_status(&bot.id, BotStatus::WaitingApproval, None);
        }
        rt.approvals.describe(
            &card.request_id,
            &card.title,
            &card.detail,
            rt.supervisor.now_ms(),
        );
        if let Err(e) = rt.host.open_card(card) {
            tracing::warn!(bot_id = %bot.id, error = %e, "bot_card_open_failed");
            // `wait` drops unanswered: the card is closed as `Stopped`.
            drop(wait);
            back_to_work(rt, bot, turn);
            return Err(CardNotShown);
        }
        let answer = pending
            .wait(Duration::from_secs(timeout_secs), &turn.cancel)
            .await;
        wait.answered = true;
        match answer {
            CardAnswer::Once => *decision = JournalDecision::ApprovedOnce,
            CardAnswer::Session => *decision = JournalDecision::ApprovedSession,
            CardAnswer::Deny => *decision = JournalDecision::Denied,
            CardAnswer::Timeout | CardAnswer::Stopped => {}
        }
        if matches!(
            answer,
            CardAnswer::Once | CardAnswer::Session | CardAnswer::Deny
        ) {
            // Clicks and keys used to answer are not a takeover, for the daemon and for the
            // helper (acked before the wait ends and before any further call). A stop cuts a
            // slow helper ack short: the checks after the card refuse the action.
            tokio::select! {
                biased;
                () = turn.cancel.cancelled() => {}
                () = rt.supervisor.card_answered(&bot.id, rt.supervisor.now_ms()) => {}
            }
        }
        answer
    };
    if answer != CardAnswer::Stopped {
        back_to_work(rt, bot, turn);
    }
    Ok(answer)
}

/// Opens the approval card and waits for the answer (SPEC section 4.1). The waiter is
/// registered before the card opens, so an early answer is not lost.
pub(crate) async fn ask_card(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: &ActiveTurn,
    call: &ComputerCall,
    info: &InspectResult,
    target: &Value,
    decision: &mut JournalDecision,
) -> Result<JournalDecision, NotRun> {
    let request_id = rt.approvals.new_request_id();
    let pending = rt.approvals.register(&bot.id, &turn.thread_id, &request_id);
    let capture = rt.screens.latest(&bot.id);
    let preview_name = format!("card_{request_id}.jpg");
    // Armed before the write: a request dropped during it still removes the file.
    let _preview_file = PreviewFile(
        (capture.is_some() && valid_bot_id(&bot.id))
            .then(|| rt.paths.journal_dir(&bot.id).join(&preview_name)),
    );
    let preview_path = match &capture {
        Some(jpeg) => write_journal_file(rt, bot, &preview_name, jpeg).await,
        None => None,
    };
    let preview_target = capture
        .as_ref()
        .filter(|_| preview_path.is_some())
        .and_then(|jpeg| preview_target(call, info, jpeg));
    let card = CardRequest {
        bot_id: bot.id.clone(),
        bot_name: bot.name.clone(),
        thread_id: turn.thread_id.clone(),
        request_id: request_id.clone(),
        title: masked_text(format!(
            "{} in {}",
            call.tool,
            call.target_app
                .as_deref()
                .map_or("an unknown app".into(), clip)
        )),
        detail: masked_text(describe_target(call, target)),
        preview_path,
        preview_target,
    };
    let timeout_secs = bot.policy.approval_timeout_secs;
    let Ok(answer) = wait_card_answer(rt, bot, turn, &card, pending, timeout_secs, decision).await
    else {
        return Err(NotRun::new(
            JournalDecision::Blocked,
            JournalOutcome::Error,
            CARD_FAILED_TEXT,
        ));
    };
    match answer {
        CardAnswer::Once => Ok(JournalDecision::ApprovedOnce),
        CardAnswer::Session => {
            turn.grants.lock().insert(grant_key(call));
            Ok(JournalDecision::ApprovedSession)
        }
        CardAnswer::Deny => Err(NotRun::new(
            JournalDecision::Denied,
            JournalOutcome::Error,
            DENIED_TEXT,
        )),
        CardAnswer::Timeout => {
            rt.host
                .close_card(&turn.thread_id, &request_id, CardAnswer::Timeout);
            Err(NotRun::new(
                JournalDecision::Timeout,
                JournalOutcome::Error,
                timeout_text(timeout_secs),
            ))
        }
        CardAnswer::Stopped => {
            rt.host
                .close_card(&turn.thread_id, &request_id, CardAnswer::Stopped);
            Err(NotRun::new(
                JournalDecision::Blocked,
                JournalOutcome::Stopped,
                STOPPED_TEXT,
            ))
        }
    }
}

/// `waiting_approval` back to `working`, unless a stop, a pause or a block changed the
/// status meanwhile.
pub(crate) fn back_to_work(rt: &BotsRuntime, bot: &Bot, turn: &ActiveTurn) {
    let waiting = rt
        .store
        .get_bot(&bot.id)
        .ok()
        .flatten()
        .is_some_and(|b| b.status == BotStatus::WaitingApproval);
    if waiting && !rt.supervisor.is_stopped() && !turn.cancel.is_cancelled() {
        rt.supervisor.set_status(&bot.id, BotStatus::Working, None);
    }
}

/// A `key` sequence: 1 to [`MAX_KEY_STEPS`] steps of at most [`KEY_STEP_MAX`] characters, so
/// the card can show all of it.
pub(crate) fn checked_keys(args: &Value) -> Result<(), String> {
    let Some(keys) = args.get("keys").and_then(Value::as_str) else {
        return Err("invalid_args: keys must be a string, such as \"cmd+s\".".into());
    };
    let steps = key_steps(keys);
    if steps.is_empty() {
        return Err("invalid_args: keys is empty.".into());
    }
    if steps.len() > MAX_KEY_STEPS {
        return Err(format!(
            "invalid_args: keys has {} steps; at most {MAX_KEY_STEPS} are allowed in one call. \
             Split the sequence into several key calls, or type text with the type tool.",
            steps.len()
        ));
    }
    if steps.iter().any(|s| s.chars().count() > KEY_STEP_MAX) {
        return Err(format!(
            "invalid_args: a key step is longer than {KEY_STEP_MAX} characters."
        ));
    }
    Ok(())
}

/// Validates `app_open` targets and replaces `path` with its canonical form, and bounds `key`
/// sequences. Arguments only the daemon sets (`expectPid`, `expectApp`, `expectApps`) are
/// dropped. `Err` is the model-facing text; nothing reaches the helper.
pub(crate) fn checked_args(tool: &str, args: &Value) -> Result<Value, String> {
    let mut args = args.clone();
    if let Some(map) = args.as_object_mut() {
        for key in EXPECT_KEYS {
            map.remove(key);
        }
    }
    let args = &args;
    if tool == "key" {
        checked_keys(args)?;
    }
    // Refused here, before any card: the user never approves what the client would refuse.
    if let Err(e) = crate::computer::check_args(tool, args) {
        return Err(match e {
            HelperError::InvalidArgs(m) => format!("invalid_args: {m}."),
            other => format!("{}: {other}", other.code()),
        });
    }
    if tool != "app_open" {
        return Ok(args.clone());
    }
    let mut out = args.clone();
    let Some(map) = out.as_object_mut() else {
        return Err("invalid_args: arguments must be an object.".into());
    };
    if map
        .get("bundleId")
        .is_some_and(|v| !v.is_null() && !v.is_string())
    {
        return Err("invalid_args: bundleId must be a string.".into());
    }
    match map.get("path") {
        None | Some(Value::Null) => {}
        Some(Value::String(p)) => {
            if !Path::new(p).is_absolute() {
                return Err("invalid_args: path must be an absolute path.".into());
            }
            let real = std::fs::canonicalize(p)
                .map_err(|_| "not_found: Nothing exists at this path.".to_string())?;
            let Some(real) = real.to_str() else {
                return Err("invalid_args: path is not valid UTF-8.".into());
            };
            map.insert("path".into(), json!(real));
        }
        Some(_) => return Err("invalid_args: path must be a string.".into()),
    }
    let given = |k: &str| map.get(k).is_some_and(|v| !v.is_null());
    if !given("bundleId") && !given("path") {
        return Err("invalid_args: give bundleId, path or both.".into());
    }
    Ok(out)
}

/// Arguments sent to `inspect`: the target only, never the text to type or the value to set.
pub(crate) fn inspect_args(args: &Value) -> Value {
    let mut out = args.clone();
    if let Some(map) = out.as_object_mut() {
        map.remove("text");
        map.remove("value");
    }
    out
}

/// App the policy judges, from what the helper resolved and never from the model's `app`:
/// the app opened for `app_open` (the frontmost app when only a path is given), the
/// element's owning app for `ax_press` and `ax_set_value` (none if the helper could not tell,
/// which fails closed), the frontmost app otherwise.
pub(crate) fn resolved_target_app(
    tool: &str,
    args: &Value,
    info: &InspectResult,
) -> Option<String> {
    match tool {
        "app_open" => args
            .get("bundleId")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| info.frontmost_app.clone()),
        "ax_press" | "ax_set_value" => info.element_app.clone(),
        _ => info.frontmost_app.clone(),
    }
}

/// Journal target of an action: [`sanitize_target`], with `app` set to the judged app.
pub(crate) fn action_target(call: &ComputerCall, info: &InspectResult) -> Value {
    let mut target = sanitize_target(&call.tool, &call.args, Some(info));
    if let Some(map) = target.as_object_mut() {
        match &call.target_app {
            Some(app) => {
                map.insert("app".into(), json!(clip(app)));
            }
            None => {
                map.remove("app");
            }
        }
    }
    target
}

pub(crate) fn shown(target: &Value, key: &str) -> String {
    match target.get(key) {
        Some(Value::String(s)) => s.clone(),
        Some(v @ (Value::Number(_) | Value::Bool(_))) => v.to_string(),
        _ => "?".into(),
    }
}

/// Card detail: what the action targets, from the sanitized target (never typed text).
pub(crate) fn describe_target(call: &ComputerCall, target: &Value) -> String {
    let f = |k: &str| shown(target, k);
    let role = target
        .get("role")
        .and_then(Value::as_str)
        .map_or(String::new(), |r| format!(" ({r})"));
    let mut text = match call.tool.as_str() {
        "ax_press" => format!("Press element {}{role}", f("elementId")),
        "ax_set_value" => format!(
            "Set the value of element {}{role}: {} characters",
            f("elementId"),
            f("chars")
        ),
        "click" => format!("Click at ({}, {})", f("x"), f("y")),
        "type" => format!("Type {} characters{role}", f("chars")),
        "key" => format!("Press {}", f("keys")),
        "scroll" => format!("Scroll at ({}, {})", f("x"), f("y")),
        "drag" => format!(
            "Drag from ({}, {}) to ({}, {})",
            f("fromX"),
            f("fromY"),
            f("toX"),
            f("toY")
        ),
        "app_open" => match (target.get("bundleId"), target.get("path")) {
            (Some(_), Some(_)) => format!("Open {} with {}", f("path"), f("bundleId")),
            (None, Some(_)) => format!("Open {}", f("path")),
            _ => format!("Open {}", f("bundleId")),
        },
        "window_focus" => match (target.get("windowId"), target.get("title")) {
            (Some(_), _) => format!("Focus window {}", f("windowId")),
            (None, Some(_)) => format!("Focus window \"{}\"", f("title")),
            _ => "Focus a window".to_string(),
        },
        other => other.to_string(),
    };
    if call.target_is_secure_field {
        text.push_str(", in a password field");
    }
    text
}

/// Width and height of a baseline or progressive JPEG, from its SOF segment.
pub(crate) fn jpeg_size(b: &[u8]) -> Option<(f64, f64)> {
    if b.get(..2)? != [0xFF, 0xD8] {
        return None;
    }
    let be16 = |i: usize| -> Option<usize> {
        Some(usize::from(*b.get(i)?) << 8 | usize::from(*b.get(i + 1)?))
    };
    let mut i = 2;
    while i + 3 < b.len() {
        if b[i] != 0xFF {
            return None;
        }
        let marker = b[i + 1];
        if marker == 0xFF {
            i += 1;
            continue;
        }
        if marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            i += 2;
            continue;
        }
        let is_sof = (0xC0..=0xCF).contains(&marker) && ![0xC4, 0xC8, 0xCC].contains(&marker);
        if is_sof {
            let (h, w) = (be16(i + 5)?, be16(i + 7)?);
            return (w > 0 && h > 0).then_some((w as f64, h as f64));
        }
        if marker == 0xD9 || marker == 0xDA {
            return None;
        }
        i += 2 + be16(i + 2)?;
    }
    None
}

/// Target box on the card preview, in fractions of the image: a 40 px square around the
/// point of `click`, `scroll` and the start of `drag` (capture pixels), the element frame
/// otherwise (screen points).
pub(crate) fn preview_target(
    call: &ComputerCall,
    info: &InspectResult,
    capture: &[u8],
) -> Option<[f64; 4]> {
    let num = |k: &str| call.args.get(k).and_then(Value::as_f64);
    let point = match call.tool.as_str() {
        "click" | "scroll" => num("x").zip(num("y")),
        "drag" => num("fromX").zip(num("fromY")),
        _ => None,
    };
    let rect = if let Some((x, y)) = point {
        let (w, h) = jpeg_size(capture).or_else(|| {
            let [sw, sh] = info.screen_size?;
            let width = f64::from(SCREENSHOT_WIDTH);
            (sw > 0.0).then(|| (width, width * sh / sw))
        })?;
        let side = 2.0 * PREVIEW_HALF_SIDE;
        [
            (x - PREVIEW_HALF_SIDE) / w,
            (y - PREVIEW_HALF_SIDE) / h,
            side / w,
            side / h,
        ]
    } else {
        // Element frames are global screen points: placed on the area the capture shows
        // (any display, or a window), the main display at the origin as a fallback.
        let [x, y, w, h] = info.element_frame?;
        let [cx, cy, cw, ch] = match info.capture_frame {
            Some(f) => f,
            None => {
                let [sw, sh] = info.screen_size?;
                [0.0, 0.0, sw, sh]
            }
        };
        if cw <= 0.0 || ch <= 0.0 {
            return None;
        }
        [(x - cx) / cw, (y - cy) / ch, w / cw, h / ch]
    };
    if !rect.iter().all(|v| v.is_finite()) {
        return None;
    }
    let x = rect[0].clamp(0.0, 1.0);
    let y = rect[1].clamp(0.0, 1.0);
    Some([
        x,
        y,
        rect[2].clamp(0.0, 1.0 - x),
        rect[3].clamp(0.0, 1.0 - y),
    ])
}

pub(crate) fn refusal(reason: &RefuseReason) -> (JournalOutcome, String) {
    match reason {
        RefuseReason::Stopped => (JournalOutcome::Stopped, STOPPED_TEXT.into()),
        RefuseReason::ScreenLocked => (JournalOutcome::ScreenLocked, SCREEN_LOCKED_TEXT.into()),
        RefuseReason::UserTookControl => {
            (JournalOutcome::UserTookControl, TOOK_CONTROL_TEXT.into())
        }
        RefuseReason::LimitReached(limit) => {
            (JournalOutcome::Error, format!("limit_reached: {limit}"))
        }
        RefuseReason::ProtectedPath => (JournalOutcome::Error, "protected_path".into()),
        RefuseReason::SessionKey => (JournalOutcome::Error, SESSION_KEY_TEXT.into()),
        RefuseReason::CaptureKey => (JournalOutcome::Error, CAPTURE_KEY_TEXT.into()),
    }
}

/// Model-facing text of a VM whose guest helper does not answer (the helper's own text).
pub(crate) const GUEST_UNAVAILABLE_TEXT: &str =
    "vm_unavailable: guest_unavailable: The guest helper in the VM does not answer.";

/// Outcome and model-facing text of a failed helper call, with its side effects on the bot.
/// `turn` is the turn the call ran for: in a VM turn, a call that went unanswered is a silent
/// guest as long as the host helper still answers its own `status` (I2). Only a host that
/// does not answer counts as a helper failure (resync, relaunch, block after three).
pub(crate) async fn helper_failure(
    rt: &BotsRuntime,
    bot: &Bot,
    turn: Option<&ActiveTurn>,
    e: &HelperError,
) -> (JournalOutcome, String) {
    if let (HelperError::HelperUnavailable(_), Some(t)) = (e, turn)
        && t.vm_id().is_some()
        && crate::computer::status(rt.helper.as_ref()).await.is_ok()
    {
        tracing::warn!(bot_id = %bot.id, "bot_vm_guest_silent");
        rt.supervisor.vm_link_lost(&bot.id);
        return (JournalOutcome::Error, GUEST_UNAVAILABLE_TEXT.into());
    }
    match e {
        HelperError::UserTookControl => {
            rt.supervisor.pause(&bot.id, PauseReason::Takeover).await;
            (JournalOutcome::UserTookControl, TOOK_CONTROL_TEXT.into())
        }
        HelperError::ScreenLocked => (JournalOutcome::ScreenLocked, SCREEN_LOCKED_TEXT.into()),
        HelperError::Stopped => (JournalOutcome::Stopped, STOPPED_TEXT.into()),
        HelperError::HelperUnavailable(_) => {
            rt.supervisor.helper_failed(&bot.id);
            (JournalOutcome::Error, HELPER_UNAVAILABLE_TEXT.into())
        }
        HelperError::PermissionMissing(m) => {
            rt.supervisor
                .set_status(&bot.id, BotStatus::Blocked, Some(m.clone()));
            (JournalOutcome::Error, format!("permission_missing: {m}"))
        }
        HelperError::TargetChanged(_) => (JournalOutcome::Error, TARGET_CHANGED_TEXT.into()),
        HelperError::NotFound(m) | HelperError::InvalidArgs(m) => {
            (JournalOutcome::Error, format!("{}: {m}", e.code()))
        }
        HelperError::Protocol(_) => (
            JournalOutcome::Error,
            "protocol_error: Fondation could not read the helper's reply.".into(),
        ),
        // The bot's VM stopped, or its guest helper went silent (P4): the next turn starts
        // the VM again. The host helper answered, so it is not relaunched. The helper's VM
        // texts are fixed.
        HelperError::Vm { code, message } => (
            JournalOutcome::Error,
            format!("vm_unavailable: {code}: {message}"),
        ),
    }
}

/// One journal row in the making.
pub(crate) struct Record {
    id: String,
    tool: &'static str,
    target: Value,
    decision: JournalDecision,
    outcome: JournalOutcome,
    duration_ms: u64,
}

impl Record {
    /// Appends the entry, publishes `BotEvent::Journal` and logs `bot_tool_call` (no target,
    /// no result, no capture in the log).
    fn save(self, rt: &BotsRuntime, bot: &Bot, turn: &ActiveTurn, thumb_path: Option<String>) {
        let mut target = self.target;
        masked_target(&mut target);
        write_entry(
            rt,
            JournalEntry {
                id: self.id,
                bot_id: bot.id.clone(),
                inbox_id: turn.inbox_id.clone(),
                tool: self.tool.to_string(),
                target,
                decision: self.decision,
                outcome: self.outcome,
                duration_ms: self.duration_ms,
                thumb_path,
                created_at: chrono::Utc::now().timestamp_millis(),
            },
        );
    }
}

/// `s` cut to [`TARGET_STRING_MAX`] characters, `…` marking a cut.
pub(crate) fn clip(s: &str) -> String {
    clip_to(s, TARGET_STRING_MAX)
}

pub(crate) fn clip_to(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max).collect();
    out.push('…');
    out
}

/// Journal target of a call: app, element, window title and coordinates only. Typed text and
/// field values never pass; `type` and `ax_set_value` record their length as `chars`. Nested
/// values are dropped and model strings are cut to 80 characters (`path` excepted). The role
/// only ever comes from `inspect`; the app does when the call does not name one.
pub fn sanitize_target(tool: &str, args: &Value, inspect: Option<&InspectResult>) -> Value {
    let mut out = Map::new();
    for key in TARGET_KEYS {
        match args.get(key) {
            // A valid `keys` is shown whole on the card (`checked_keys` bounds it).
            Some(Value::String(s)) if key == "keys" => {
                out.insert(key.to_string(), json!(clip_to(s, KEYS_MAX)));
            }
            Some(Value::String(s)) if key != "path" => {
                out.insert(key.to_string(), json!(clip(s)));
            }
            Some(v) if v.is_string() || v.is_number() || v.is_boolean() => {
                out.insert(key.to_string(), v.clone());
            }
            _ => {}
        }
    }
    if let Some(i) = inspect {
        let app = i.element_app.as_ref().or(i.frontmost_app.as_ref());
        if let Some(app) = app
            && !out.contains_key("app")
        {
            out.insert("app".into(), json!(app));
        }
        let role = i.element_role.as_ref().or(i.focused_role.as_ref());
        if let Some(role) = role {
            out.insert("role".into(), json!(clip(role)));
        }
    }
    let typed = match tool {
        "type" => Some("text"),
        "ax_set_value" => Some("value"),
        _ => None,
    };
    if let Some(field) = typed {
        let chars = args
            .get(field)
            .and_then(Value::as_str)
            .map_or(0, |s| s.chars().count());
        out.insert("chars".into(), json!(chars));
    }
    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::inbox::{InboxOrigin, InboxSource, NewInboxEntry};
    use crate::test_support::{FakeHelper, FakeStep, TestRuntime, runtime, test_bot};

    const BOT: &str = "bot_a";
    const THREAD: &str = "thread_a";
    const TEXTEDIT: &str = "com.apple.TextEdit";
    const KEY: &str = "sk-test-gateway-key-42";

    fn rig(f: impl FnOnce(&mut Bot)) -> (tempfile::TempDir, TestRuntime) {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        let mut b = test_bot(BOT, THREAD);
        f(&mut b);
        t.rt.store.create_bot(&b).unwrap();
        (dir, t)
    }

    fn bot(t: &TestRuntime) -> Bot {
        t.rt.store.get_bot(BOT).unwrap().unwrap()
    }

    fn auto_textedit(b: &mut Bot) {
        b.mode = BotMode::Auto;
        b.policy.allowed_apps = vec![TEXTEDIT.into()];
    }

    /// The native reference of the running turn (`inbox_1` when none runs).
    fn native(t: &TestRuntime) -> NativeTurnRef {
        let inbox_id =
            t.rt.supervisor
                .active_turn(BOT)
                .map_or_else(|| "inbox_1".to_string(), |turn| turn.inbox_id.clone());
        NativeTurnRef {
            bot: bot(t),
            inbox_id,
            thread_id: THREAD.into(),
            run_id: "run_1".into(),
            redactor: Redactor::new([KEY]),
        }
    }

    /// An element of TextEdit, focus read.
    fn inspect_textedit(t: &TestRuntime) {
        t.helper.push_reply(
            "inspect",
            Ok(FakeHelper::ok_response(
                "",
                json!({
                    "frontmostApp": TEXTEDIT,
                    "elementApp": TEXTEDIT,
                    "elementRole": "AXButton",
                    "focusKnown": true,
                }),
            )),
        );
    }

    fn journal(t: &TestRuntime) -> Vec<JournalEntry> {
        let mut page = t.rt.store.journal_page(BOT, None, 50, None).unwrap();
        page.reverse();
        page
    }

    /// Starts a real turn through the supervisor and returns it while the engine waits.
    async fn running_turn(t: &TestRuntime) -> (Arc<ActiveTurn>, Arc<tokio::sync::Notify>) {
        let gate = Arc::new(tokio::sync::Notify::new());
        t.engine.script(vec![FakeStep::Gate(gate.clone())]);
        t.rt.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: BOT.into(),
                    source: InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: "work".into(),
                    origin: InboxOrigin::Local,
                },
                1,
            )
            .unwrap();
        t.rt.supervisor.start();
        t.rt.supervisor.notify(BOT);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(turn) = t.rt.supervisor.active_turn(BOT) {
                return (turn, gate);
            }
            assert!(tokio::time::Instant::now() < deadline, "no turn started");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    async fn wait_card(t: &TestRuntime, n: usize) -> CardRequest {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(c) = t.host.cards.lock().get(n - 1).cloned() {
                return c;
            }
            assert!(tokio::time::Instant::now() < deadline, "no card {n}");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    #[tokio::test]
    async fn gateway_matches_mcp_path() {
        let (_d, t) = rig(auto_textedit);
        let (_turn, _gate) = running_turn(&t).await;
        let nt = native(&t);
        let args = json!({"app": TEXTEDIT, "elementId": "e1"});
        inspect_textedit(&t);
        let out = execute_computer_call(&t.rt, &nt, "ax_press", args.clone()).await;
        assert_eq!(out.decision, JournalDecision::Auto);
        assert_eq!(out.outcome, JournalOutcome::Ok);
        assert!(out.result.is_ok(), "{:?}", out.result);
        assert!(out.limit_reached.is_none());
        assert_eq!(out.mcp["isError"], false);
        let j = journal(&t);
        assert_eq!(j.len(), 1);
        assert_eq!(j[0].tool, "ax_press");
        assert_eq!(j[0].decision, JournalDecision::Auto);
        assert_eq!(j[0].outcome, JournalOutcome::Ok);
        assert_eq!(j[0].inbox_id, _turn.inbox_id);
        // The MCP path runs the same chain and returns the same result.
        inspect_textedit(&t);
        let b = bot(&t);
        let mcp = call_in_thread(&t.rt, &b, THREAD, "ax_press", &args, None).await;
        assert_eq!(mcp.mcp, out.mcp);
        assert_eq!(mcp.decision, out.decision);
        let j = journal(&t);
        assert_eq!(j.len(), 2);
        assert_eq!(j[1].target, j[0].target);
        assert_eq!(t.helper.calls_for("ax_press").len(), 2);
        assert_eq!(_turn.actions.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn gateway_reports_action_limit() {
        let (_d, t) = rig(|b| {
            auto_textedit(b);
            b.limits.max_actions_per_turn = 1;
        });
        let (turn, _gate) = running_turn(&t).await;
        let nt = native(&t);
        let args = json!({"elementId": "e1"});
        inspect_textedit(&t);
        let first = execute_computer_call(&t.rt, &nt, "ax_press", args.clone()).await;
        assert!(first.result.is_ok(), "{:?}", first.result);
        assert!(first.limit_reached.is_none());
        inspect_textedit(&t);
        let second = execute_computer_call(&t.rt, &nt, "ax_press", args).await;
        assert_eq!(
            second.limit_reached.as_deref(),
            Some("max_actions_per_turn")
        );
        assert_eq!(second.decision, JournalDecision::Blocked);
        assert_eq!(
            second.result.unwrap_err(),
            "limit_reached: max_actions_per_turn"
        );
        // No helper call for the action itself: only the first one ran.
        assert_eq!(t.helper.calls_for("ax_press").len(), 1);
        assert_eq!(
            *turn.forced_outcome.lock(),
            Some(TurnOutcome::LimitReached("max_actions_per_turn".into()))
        );
        assert_eq!(journal(&t).len(), 2);
    }

    #[tokio::test]
    async fn native_results_and_journal_mask_the_key() {
        let (_d, t) = rig(auto_textedit);
        let (_turn, _gate) = running_turn(&t).await;
        let nt = native(&t);
        inspect_textedit(&t);
        t.helper.push_reply(
            "ax_press",
            Ok(FakeHelper::ok_response(
                "",
                json!({ "value": format!("key {KEY}") }),
            )),
        );
        let out = execute_computer_call(
            &t.rt,
            &nt,
            "ax_press",
            json!({"elementId": "e1", "title": format!("window {KEY}")}),
        )
        .await;
        let resp = out.result.as_ref().expect("ok");
        let text = serde_json::to_string(&resp.result).unwrap();
        assert!(!text.contains(KEY) && text.contains("[redacted]"), "{text}");
        assert!(!out.mcp.to_string().contains(KEY), "{}", out.mcp);
        let j = journal(&t);
        let target = j[0].target.to_string();
        assert!(
            !target.contains(KEY) && target.contains("[redacted]"),
            "{target}"
        );
        // The MCP path has no key to mask and leaves the target as it is.
        inspect_textedit(&t);
        let b = bot(&t);
        call_in_thread(
            &t.rt,
            &b,
            THREAD,
            "ax_press",
            &json!({"title": "plain"}),
            None,
        )
        .await;
        assert_eq!(journal(&t)[1].target["title"], "plain");
    }

    #[tokio::test]
    async fn native_turn_narrows_the_mode() {
        let (_d, t) = rig(auto_textedit);
        let (_turn, _gate) = running_turn(&t).await;
        let mut nt = native(&t);
        nt.bot.mode = BotMode::Supervised;
        inspect_textedit(&t);
        let rt = t.rt.clone();
        let call = tokio::spawn(async move {
            execute_computer_call(&rt, &nt, "ax_press", json!({"elementId": "e1"})).await
        });
        let card = wait_card(&t, 1).await;
        assert!(t.host.answer_card(&card.request_id, false, None));
        let out = call.await.unwrap();
        assert_eq!(out.decision, JournalDecision::Denied);
        assert_eq!(out.result.unwrap_err(), DENIED_TEXT);
        assert!(t.helper.calls_for("ax_press").is_empty());
    }

    #[test]
    fn current_bot_reads_the_stored_settings() {
        let (_d, t) = rig(auto_textedit);
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        let nt = native(&t);
        let mut b = bot(&t);
        b.mode = BotMode::Supervised;
        b.policy.allowed_folders = vec!["/tmp/elsewhere".into()];
        t.rt.store.update_bot(&b).unwrap();
        let now = gate.current_bot(&nt).unwrap();
        assert_eq!(now.mode, BotMode::Supervised);
        assert_eq!(
            now.policy.allowed_folders,
            vec!["/tmp/elsewhere".to_string()]
        );
        let mut other = native(&t);
        other.thread_id = "thread_other".into();
        assert!(gate.current_bot(&other).is_none());
        assert!(SupervisorToolGate::new().current_bot(&nt).is_none());
    }

    #[tokio::test]
    async fn no_turn_and_other_thread_are_refused() {
        let (_d, t) = rig(auto_textedit);
        let nt = native(&t);
        let out = execute_computer_call(&t.rt, &nt, "ax_press", json!({})).await;
        assert_eq!(out.result.unwrap_err(), NO_TURN);
        assert_eq!(out.decision, JournalDecision::Blocked);
        let mut other = native(&t);
        other.thread_id = "thread_other".into();
        let out = execute_computer_call(&t.rt, &other, "ax_press", json!({})).await;
        assert_eq!(out.result.unwrap_err(), NOT_HOME_THREAD);
        assert!(journal(&t).is_empty());
        assert_eq!(t.helper.call_count(), 0);
    }

    #[tokio::test]
    async fn approve_opens_the_card_and_keeps_a_session_grant() {
        let (_d, t) = rig(|b| b.mode = BotMode::Supervised);
        let (turn, _gate) = running_turn(&t).await;
        let gate = Arc::new(SupervisorToolGate::with_runtime(t.rt.clone()));
        let nt = native(&t);
        let target = json!({"command": format!("echo {KEY}"), "cwd": "/tmp"});
        let ask = |gate: Arc<SupervisorToolGate>, nt: NativeTurnRef, target: Value| {
            tokio::spawn(async move { gate.approve(&nt, "shell", &target).await })
        };
        let call = ask(gate.clone(), nt.clone(), target.clone());
        let card = wait_card(&t, 1).await;
        assert_eq!(
            card.title,
            if cfg!(windows) {
                "shell on this PC"
            } else {
                "shell on this Mac"
            }
        );
        assert_eq!(card.detail, "Run in /tmp: echo [redacted]");
        assert_eq!(card.thread_id, THREAD);
        assert_eq!(bot(&t).status, BotStatus::WaitingApproval);
        assert_eq!(turn.card_waits.load(Ordering::SeqCst), 1);
        assert!(t.host.answer_card(
            &card.request_id,
            true,
            Some(fondation_protocol::APPROVE_SESSION_TEXT)
        ));
        assert_eq!(call.await.unwrap(), JournalDecision::ApprovedSession);
        assert_eq!(bot(&t).status, BotStatus::Working);
        assert_eq!(turn.card_waits.load(Ordering::SeqCst), 0);
        // Same tool and target: the grant answers, no new card.
        assert_eq!(
            gate.approve(&nt, "shell", &target).await,
            JournalDecision::ApprovedSession
        );
        assert_eq!(t.host.cards.lock().len(), 1);
        // Another target asks again; a denial reads `Denied`.
        let call = ask(gate.clone(), nt.clone(), json!({"path": "/tmp/b.txt"}));
        let card = wait_card(&t, 2).await;
        assert!(t.host.answer_card(&card.request_id, false, None));
        assert_eq!(call.await.unwrap(), JournalDecision::Denied);
        let call = ask(gate.clone(), nt.clone(), json!({"path": "/tmp/c.txt"}));
        let card = wait_card(&t, 3).await;
        assert!(t.host.answer_card(&card.request_id, true, None));
        assert_eq!(call.await.unwrap(), JournalDecision::ApprovedOnce);
    }

    #[tokio::test]
    async fn approve_times_out_and_refuses_when_stopped() {
        let (_d, t) = rig(|b| {
            b.mode = BotMode::Supervised;
            b.policy.approval_timeout_secs = 1;
        });
        let (_turn, _gate) = running_turn(&t).await;
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        let nt = native(&t);
        let target = json!({"path": "/tmp/a.txt"});
        assert_eq!(
            gate.approve(&nt, "write_file", &target).await,
            JournalDecision::Timeout
        );
        let card = t.host.cards.lock()[0].clone();
        assert_eq!(
            t.host.closed.lock().clone(),
            vec![(THREAD.to_string(), card.request_id, CardAnswer::Timeout)]
        );
        assert!(!gate.stopped());
        t.rt.supervisor.stop_all().await.unwrap();
        assert!(gate.stopped());
        assert_eq!(
            gate.approve(&nt, "write_file", &target).await,
            JournalDecision::Blocked
        );
        assert_eq!(t.host.cards.lock().len(), 1);
    }

    /// The native engine's proactive tools run the MCP server's code on the bot's own files:
    /// no card, no helper call, no action counted.
    #[tokio::test]
    async fn native_proactive_tools_write_the_bot_files() {
        let (_d, t) = rig(|b| b.mode = BotMode::Supervised);
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        let nt = native(&t);
        let added = gate
            .proactive(
                &nt,
                "loop_add",
                &json!({"title": "Call the landlord", "due": "2026-12-17"}),
            )
            .unwrap();
        assert!(added.contains("Call the landlord"), "{added}");
        let now = t.rt.supervisor.now_ms();
        let open = crate::proactive::loops::list(&t.rt.paths, BOT, now);
        assert_eq!(open.len(), 1);
        let listed = gate.proactive(&nt, "loop_list", &json!({})).unwrap();
        assert!(listed.contains(&open[0].id));
        gate.proactive(&nt, "loop_done", &json!({"id": open[0].id}))
            .unwrap();
        let missing = gate
            .proactive(&nt, "loop_done", &json!({"id": "nope"}))
            .unwrap_err();
        assert!(missing.contains("loop_list"), "{missing}");
        assert!(gate.proactive(&nt, "loop_add", &json!({})).is_err());
        let s = gate
            .proactive(
                &nt,
                "memory_suggest",
                &json!({"text": "Prefers mornings", "reason": "said so"}),
            )
            .unwrap();
        assert!(s.starts_with("Suggestion "), "{s}");
        assert_eq!(
            crate::proactive::suggestions::pending(&t.rt.paths, BOT).len(),
            1
        );
        assert!(t.host.cards.lock().is_empty());
        assert_eq!(t.helper.call_count(), 0);
        assert!(
            SupervisorToolGate::new()
                .proactive(&nt, "loop_list", &json!({}))
                .is_err()
        );
    }

    #[tokio::test]
    async fn gate_without_runtime_fails_closed() {
        let (_d, t) = rig(auto_textedit);
        let gate = SupervisorToolGate::new();
        let nt = native(&t);
        assert!(gate.stopped());
        assert_eq!(
            gate.approve(&nt, "shell", &json!({})).await,
            JournalDecision::Blocked
        );
        let out = gate.computer(&nt, "ax_press", json!({})).await;
        assert!(out.result.is_err());
        assert_eq!(t.helper.call_count(), 0);
    }

    #[tokio::test]
    async fn native_journal_rows_mask_the_key() {
        let (_d, t) = rig(auto_textedit);
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        let nt = native(&t);
        gate.journal(
            &nt,
            NativeJournal {
                tool: "shell".into(),
                target: json!({"command": format!("echo {KEY}"), "cwd": "/tmp"}),
                decision: JournalDecision::ApprovedOnce,
                outcome: JournalOutcome::Ok,
                duration_ms: 7,
            },
        );
        let j = journal(&t);
        assert_eq!(j.len(), 1);
        assert_eq!(j[0].tool, "shell");
        assert_eq!(j[0].inbox_id, "inbox_1");
        assert_eq!(j[0].duration_ms, 7);
        assert_eq!(j[0].target["command"], "echo [redacted]");
    }
    #[tokio::test]
    async fn stale_native_turn_never_acts() {
        let (_d, t) = rig(auto_textedit);
        let (_turn, _gate) = running_turn(&t).await;
        let mut old = native(&t);
        old.inbox_id = "inbox_of_an_earlier_turn".into();
        inspect_textedit(&t);
        let out = execute_computer_call(&t.rt, &old, "ax_press", json!({"elementId": "e1"})).await;
        assert_eq!(out.result.unwrap_err(), NO_TURN);
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        assert_eq!(
            gate.approve(&old, "shell", &json!({"command": "ls"})).await,
            JournalDecision::Blocked
        );
        assert!(t.host.cards.lock().is_empty());
        assert!(t.helper.calls_for("inspect").is_empty());
        assert!(t.helper.calls_for("ax_press").is_empty());
        assert!(journal(&t).is_empty());
    }

    #[tokio::test]
    async fn mcp_path_keeps_no_copy_of_the_reply() {
        let (_d, t) = rig(auto_textedit);
        let (_turn, _gate) = running_turn(&t).await;
        inspect_textedit(&t);
        let b = bot(&t);
        let out = call_in_thread(
            &t.rt,
            &b,
            THREAD,
            "ax_press",
            &json!({"elementId": "e1"}),
            None,
        )
        .await;
        assert_eq!(out.outcome, JournalOutcome::Ok);
        assert_eq!(out.mcp["isError"], false);
        assert!(out.result.is_err(), "the MCP path only reads `mcp`");
    }

    #[tokio::test]
    async fn native_card_texts_mask_the_key() {
        let (_d, t) = rig(|b| b.mode = BotMode::Supervised);
        let (_turn, _gate) = running_turn(&t).await;
        let nt = native(&t);
        inspect_textedit(&t);
        let rt = t.rt.clone();
        let call = tokio::spawn(async move {
            execute_computer_call(&rt, &nt, "ax_press", json!({ "elementId": KEY })).await
        });
        let card = wait_card(&t, 1).await;
        assert!(!card.detail.contains(KEY), "{}", card.detail);
        assert_eq!(card.detail, "Press element [redacted] (AXButton)");
        assert!(t.host.answer_card(&card.request_id, false, None));
        assert_eq!(call.await.unwrap().decision, JournalDecision::Denied);
    }

    /// The native path reaches the P1 protections: a session shortcut is refused without a
    /// card, and an approved card is judged again on a fresh `inspect`.
    #[tokio::test]
    async fn native_path_keeps_the_p1_protections() {
        let (_d, t) = rig(|b| b.mode = BotMode::FullAccess);
        let (_turn, _gate) = running_turn(&t).await;
        let nt = native(&t);
        inspect_textedit(&t);
        let out = execute_computer_call(&t.rt, &nt, "key", json!({"keys": "cmd+shift+q"})).await;
        assert_eq!(out.result.unwrap_err(), SESSION_KEY_TEXT);
        assert_eq!(out.decision, JournalDecision::Blocked);
        assert!(t.host.cards.lock().is_empty());
        assert!(t.helper.calls_for("key").is_empty());

        let mut b = bot(&t);
        b.mode = BotMode::Supervised;
        t.rt.store.update_bot(&b).unwrap();
        let nt = native(&t);
        inspect_textedit(&t);
        let rt = t.rt.clone();
        let call = tokio::spawn(async move {
            execute_computer_call(&rt, &nt, "type", json!({"text": "hello"})).await
        });
        let card = wait_card(&t, 1).await;
        t.helper.push_reply(
            "inspect",
            Ok(FakeHelper::ok_response(
                "",
                json!({"frontmostApp": "com.apple.Terminal", "focusKnown": true}),
            )),
        );
        assert!(t.host.answer_card(&card.request_id, true, None));
        let out = call.await.unwrap();
        let text = out.result.unwrap_err();
        assert!(text.starts_with("target_changed:"), "{text}");
        assert_eq!(t.helper.calls_for("inspect").len(), 3);
        assert!(t.helper.calls_for("type").is_empty());
    }
    #[tokio::test]
    async fn local_actions_share_the_turn_budget() {
        let (_d, t) = rig(|b| {
            auto_textedit(b);
            b.limits.max_actions_per_turn = 2;
        });
        let (turn, _gate) = running_turn(&t).await;
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        let nt = native(&t);
        let mut stale = nt.clone();
        stale.inbox_id = "inbox_of_an_earlier_turn".into();
        assert_eq!(gate.take_action(&stale), ActionGrant::NoTurn);
        // One computer action, then one local action: the budget of 2 is spent.
        inspect_textedit(&t);
        let out = execute_computer_call(&t.rt, &nt, "ax_press", json!({"elementId": "e1"})).await;
        assert!(out.result.is_ok(), "{:?}", out.result);
        assert_eq!(gate.take_action(&nt), ActionGrant::Granted);
        assert_eq!(turn.actions.load(Ordering::SeqCst), 2);
        assert_eq!(
            gate.take_action(&nt),
            ActionGrant::LimitReached("max_actions_per_turn".into())
        );
        assert_eq!(
            *turn.forced_outcome.lock(),
            Some(TurnOutcome::LimitReached("max_actions_per_turn".into()))
        );
        assert_eq!(gate.take_action(&nt), ActionGrant::NoTurn);
        assert_eq!(
            SupervisorToolGate::new().take_action(&nt),
            ActionGrant::NoTurn
        );
    }

    /// A `key` member with `repeat` runs once per repeat through the real gate: each repeat
    /// is one action, and the repeat past the budget is refused without a helper call.
    #[tokio::test]
    async fn repeated_key_counts_one_action_per_repeat() {
        use crate::engine_native::tools::{Routed, route};
        use crate::engine_native::wire::ToolCall;
        let (_d, t) = rig(|b| {
            auto_textedit(b);
            b.limits.max_actions_per_turn = 2;
        });
        let (turn, _gate) = running_turn(&t).await;
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        let nt = native(&t);
        let call = ToolCall {
            id: "k1".into(),
            name: "key".into(),
            input: json!({"text": "Return", "repeat": 3}),
            toolset: Some("computer".into()),
        };
        let Routed::Computer { tool, args, repeat } = route(&call) else {
            panic!("key is not routed to the computer");
        };
        assert_eq!((tool.as_str(), repeat), ("key", 3));
        let mut outs = Vec::new();
        for _ in 0..repeat {
            inspect_textedit(&t);
            outs.push(gate.computer(&nt, &tool, args.clone()).await);
        }
        assert!(outs[0].result.is_ok(), "{:?}", outs[0].result);
        assert!(outs[1].result.is_ok(), "{:?}", outs[1].result);
        assert_eq!(
            outs[2].limit_reached.as_deref(),
            Some("max_actions_per_turn")
        );
        assert_eq!(t.helper.calls_for("key").len(), 2);
        assert_eq!(turn.actions.load(Ordering::SeqCst), 2);
        assert_eq!(journal(&t).len(), 3);
    }

    /// Review I1, native path: `bot_send` through the gate needs the bot as stored in this
    /// home thread and the live turn of this inbox entry, not paused and not ended.
    #[tokio::test]
    async fn native_team_call_needs_the_live_turn() {
        let (_d, t) = rig(|_| {});
        let mut b = test_bot("bot_b", "thread_b");
        b.name = "B".into();
        t.rt.store.create_bot(&b).unwrap();
        t.rt.team
            .set_settings(
                BOT,
                crate::team::TeamSettings {
                    reachable: vec!["bot_b".into()],
                },
            )
            .unwrap();
        let gate = SupervisorToolGate::with_runtime(t.rt.clone());
        let args = || json!({"botId": "bot_b", "message": "hi"});
        let (text, err) = gate.team(&native(&t), "bot_send", args()).await;
        assert!(err && text.starts_with("no_turn:"), "{text}");

        let (_turn, _hold) = running_turn(&t).await;
        let mut elsewhere = native(&t);
        elsewhere.thread_id = "thread_other".into();
        let (text, err) = gate.team(&elsewhere, "bot_send", args()).await;
        assert!(err && text == NOT_HOME_THREAD, "{text}");
        let mut stale = native(&t);
        stale.inbox_id = "inb_old".into();
        let (text, err) = gate.team(&stale, "bot_send", args()).await;
        assert!(err && text.starts_with("no_turn:"), "{text}");

        let (text, err) = gate.team(&native(&t), "bot_send", args()).await;
        assert!(
            !err && text.starts_with("Sent to B (message 1/10"),
            "{text}"
        );

        t.rt.supervisor.pause(BOT, PauseReason::User).await;
        let (text, err) = gate.team(&native(&t), "bot_send", args()).await;
        assert!(err && text.starts_with("paused:"), "{text}");
        t.rt.supervisor.resume(BOT).await;

        let nt = native(&t);
        t.rt.supervisor
            .end_turn(BOT, TurnOutcome::LimitReached("x".into()));
        let (text, err) = gate.team(&nt, "bot_send", args()).await;
        assert!(err && text.starts_with("no_turn:"), "{text}");
        assert!(journal(&t).is_empty());
    }
}
