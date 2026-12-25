//! Tool gate of the native engine: what its agent loop asks of the daemon for each tool call.
//!
//! Computer tools go through the same chain as a `fondation-computer` MCP call
//! ([`crate::computer::gateway`]): screen lease, webhook clamp, target from the helper, policy,
//! card, helper call, journal and action counter. Local tools (`shell`, `read_file`,
//! `write_file`) are judged by [`crate::engine_native::native_policy`]; the gate only opens
//! their approval card and writes their journal row. The proactive tools (open loops, memory
//! suggestions) run the same code as the `fondation-computer` MCP server's.

use async_trait::async_trait;
use serde_json::Value;

use crate::computer::HelperResponse;
use crate::engine_native::redact::Redactor;
use crate::journal::{JournalDecision, JournalOutcome};
use crate::model::Bot;

/// The native turn a tool call belongs to.
#[derive(Debug, Clone)]
pub struct NativeTurnRef {
    pub bot: Bot,
    pub inbox_id: String,
    pub thread_id: String,
    pub run_id: String,
    /// Masks the turn's API key in thread rows, tool results and journal targets.
    pub redactor: Redactor,
}

/// What a computer tool call came to.
#[derive(Debug, Clone)]
pub struct GateOutcome {
    /// Journal decision of the call's row.
    pub decision: JournalDecision,
    /// Journal outcome of the call's row.
    pub outcome: JournalOutcome,
    /// `Ok`: the helper's reply (result, capture). `Err`: the model-facing text, which starts
    /// with the error code (`screen_locked: ...`, `limit_reached: max_actions_per_turn`, ...).
    pub result: Result<HelperResponse, String>,
    /// The turn's action budget is spent (the limit's name): the turn ends with
    /// `LimitReached`.
    pub limit_reached: Option<String>,
    /// The same call as an MCP `tools/call` result, as the `fondation-computer` server returns
    /// it.
    pub mcp: Value,
}

/// Journal row of a local tool call (`shell`, `read_file`, `write_file`).
#[derive(Debug, Clone)]
pub struct NativeJournal {
    pub tool: String,
    pub target: Value,
    pub decision: JournalDecision,
    pub outcome: JournalOutcome,
    pub duration_ms: u64,
}

/// Answer of [`ToolGate::take_action`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActionGrant {
    /// Counted: the action may run.
    Granted,
    /// The turn's action budget is spent (the `BotLimits` field): the turn ends with
    /// `LimitReached`, the action does not run.
    LimitReached(String),
    /// The turn is no longer running (stopped, cancelled, or another turn runs).
    NoTurn,
}

#[async_trait]
pub trait ToolGate: Send + Sync {
    /// One `fondation-computer` tool call, through the P1 chain.
    async fn computer(&self, turn: &NativeTurnRef, tool: &str, args: Value) -> GateOutcome;
    /// Approval card for a local tool call the policy cards. `ApprovedOnce`,
    /// `ApprovedSession` (also when a session grant of this turn covers `tool` and `target`),
    /// `Denied`, `Timeout`, or `Blocked` (stop, no running turn, card not shown).
    async fn approve(&self, turn: &NativeTurnRef, tool: &str, target: &Value) -> JournalDecision;
    /// The global stop is on.
    fn stopped(&self) -> bool;
    /// Writes the journal row of a local tool call.
    fn journal(&self, turn: &NativeTurnRef, entry: NativeJournal);
    /// The turn's bot as stored now (mode, allowed folders), read again before each local tool
    /// call as the computer calls do. `None` when it is gone, has another home thread, or the
    /// store cannot be read: the call does not run. The loop keeps the narrower of this mode
    /// and the turn's.
    fn current_bot(&self, turn: &NativeTurnRef) -> Option<Bot>;
    /// Counts one local tool action (`shell`, `read_file`, `write_file`) against the turn's
    /// `max_actions_per_turn`, the same counter as the computer actions. Call it once the
    /// action is allowed, right before it runs.
    fn take_action(&self, turn: &NativeTurnRef) -> ActionGrant;
    /// `bot_list` or `bot_send` (P4) for the turn's bot: `(text, is_error)`. Not a computer
    /// action: no policy, card, journal row or action counted. The default (a gate without the
    /// team) refuses.
    async fn team(&self, turn: &NativeTurnRef, tool: &str, args: Value) -> (String, bool) {
        let _ = (turn, args);
        (format!("{tool}: team tools are not available here"), true)
    }
    /// One proactive tool (`loop_add`, `loop_list`, `loop_done`, `loop_snooze`,
    /// `memory_suggest`, SPEC 13.4 and 13.5): the model-facing text, `Err` for an error. They
    /// touch only the bot's own files: no policy, card, journal row or action.
    fn proactive(
        &self,
        _turn: &NativeTurnRef,
        tool: &str,
        _args: &Value,
    ) -> Result<String, String> {
        Err(format!("{tool}: not available"))
    }
    /// One Mail, calendar or reminders tool (`mail_list`, `mail_read`, `calendar_events`,
    /// `reminders_list`, SPEC 13.9): the model-facing text, `Err` for an error. They only read
    /// the user's data on this Mac: no card, journal row or action.
    async fn local_data(
        &self,
        _turn: &NativeTurnRef,
        tool: &str,
        _args: &Value,
    ) -> Result<String, String> {
        Err(format!("{tool}: not available"))
    }
    /// An `html_*` tool or `media_send`, in the bot's own chat, `Err` for an error. No
    /// policy, card or action: a page has no network, and a file comes from the bot's folders.
    async fn visual(&self, _turn: &NativeTurnRef, tool: &str, _: Value) -> Result<String, String> {
        Err(format!("{tool}: not available"))
    }
    /// `request_secret`, in the bot's own chat. The person answers its card; the text names
    /// files, never a value.
    async fn secret(&self, _turn: &NativeTurnRef, _args: Value) -> Result<String, String> {
        Err("request_secret: not available".into())
    }
}

/// The outcome with the key masked in every text: helper result, error text, MCP text parts.
pub(crate) fn redacted(mut out: GateOutcome, redactor: &Redactor) -> GateOutcome {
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

/// `(text, is_error)` of a bot tool as the gate answers it.
pub(crate) fn split_result((text, is_error): (String, bool)) -> Result<String, String> {
    if is_error { Err(text) } else { Ok(text) }
}
