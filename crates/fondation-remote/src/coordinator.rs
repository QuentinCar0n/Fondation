//! Coordinator chats (#12, `docs/specs/2026-12-21-coordinator-chat.md`), the daemon side:
//! - the report of a sub-agent's ended turn, added to its parent ([`write_report`]) and handed
//!   to the coordinator's next turn ([`take_context`]), so it knows without polling;
//! - the summary of that report, written by the model chosen for thread titles when the answer
//!   is long ([`summarize_with`]), or the answer cut at [`SUMMARY_MAX_CHARS`];
//! - the running turns of one provider account, at most `max_turns_per_account` at once
//!   ([`turn_slot`]), a sub-agent's card saying when its turn waits for a slot;
//! - the two limits from Settings ([`apply_limits`]).

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, RunState, ServerSettings, TurnChoices, TurnItemKind,
};
use fondation_providers::ProviderAdapter;
use fondation_store::{FondationStore, StoreError};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use tokio::sync::Notify;

use crate::FondationRuntime;
use crate::thread_titles::{self, Runner};

/// Turns one provider account runs at once by default, across every thread (owner decision 4).
pub const MAX_TURNS_PER_ACCOUNT: usize = 6;

/// How long the report waits for the summary model before it uses the cut answer.
const SUMMARY_TIMEOUT: Duration = Duration::from_secs(45);

const SUMMARY_SYSTEM: &str = "You summarize the work of a coding agent for the person who asked for it. Reply with the summary only.";

/// How long the switch to coordinator waits for an ACP agent's first answer.
const ASK_TIMEOUT: Duration = Duration::from_secs(10);

/// Longest report summary (characters): the child's last answer is cut there.
pub const SUMMARY_MAX_CHARS: usize = 400;

/// Reports the coordinator has not seen yet, by parent thread.
fn pending_key(parent: &str) -> String {
    format!("coordinator_reports:{parent}")
}

/// The row of [`pending_key`].
#[derive(Debug, Default, Serialize, Deserialize)]
struct PendingReports {
    lines: Vec<String>,
    /// The first ones are in the prompt of a turn that did not start yet.
    #[serde(default)]
    given: usize,
}

impl PendingReports {
    fn read(row: Option<serde_json::Value>) -> Self {
        match row {
            // Written by an older daemon: the lines alone.
            Some(v) if v.is_array() => Self {
                lines: serde_json::from_value(v).unwrap_or_default(),
                given: 0,
            },
            Some(v) => serde_json::from_value(v).unwrap_or_default(),
            None => Self::default(),
        }
    }
}

/// Changes the reports `parent` has not seen, in one step: two sub-agents can end together.
fn change_pending<T>(
    store: &FondationStore,
    parent: &str,
    change: impl FnOnce(&mut PendingReports) -> T,
) -> Option<T> {
    store
        .update_kv(&pending_key(parent), crate::now_ms(), |row| {
            let mut reports = PendingReports::read(row);
            let out = change(&mut reports);
            let row = serde_json::to_value(&reports).map_err(StoreError::from)?;
            Ok::<_, StoreError>((row, out))
        })
        .map_err(
            |e| tracing::warn!(thread_id = %parent, error = %e, "coordinator_reports_not_saved"),
        )
        .ok()
}

/// A sub-agent's turn that ended. The child may already run its next one.
#[derive(Debug, Clone)]
pub(crate) struct Ended {
    pub parent: String,
    pub child: String,
    pub run_id: String,
    pub outcome: String,
}

impl Ended {
    /// One report per ended turn: a second try of the same one is answered by its receipt.
    fn key(&self) -> String {
        format!("report_{}_{}", self.child, self.run_id)
    }
}

/// `WriteSubagentReport`: the answer of the ended turn, summed up, becomes a report row in its
/// parent. A coordinator parent also gets it in its next turn's prompt. A long answer is summed
/// up by the titles model in the background; the cut answer stands in when it cannot.
pub(crate) fn write_report(rt: &Arc<FondationRuntime>, ended: Ended) {
    let rt = Arc::clone(rt);
    match tokio::runtime::Handle::try_current() {
        Ok(h) => {
            h.spawn(async move {
                let runner = thread_titles::spawn_runner();
                write_report_with(&rt, &runner, &ended).await;
            });
        }
        Err(_) => {
            let summary = plain_summary(&rt, &ended);
            add_report(&rt, &ended, summary);
        }
    }
}

/// [`write_report`] with the model call given (tests pass a fake CLI).
pub(crate) async fn write_report_with(rt: &Arc<FondationRuntime>, runner: &Runner, ended: &Ended) {
    let child = &ended.child;
    let mut summary = plain_summary(rt, ended);
    if ended.outcome == fondation_protocol::subagent_status::COMPLETED
        && let Some(answer) = last_answer(&rt.store, ended)
        && answer.chars().count() > SUMMARY_MAX_CHARS
    {
        let task = first_task(&rt.store, child).unwrap_or_default();
        match tokio::time::timeout(
            SUMMARY_TIMEOUT,
            summarize_with(rt, runner, child, &task, &answer),
        )
        .await
        {
            Ok(Some(s)) => summary = s,
            Ok(None) => {}
            Err(_) => {
                tracing::info!(child_thread_id = %child, "subagent_summary_timed_out");
            }
        }
    }
    add_report(rt, ended, summary);
}

/// Reports a stop of the daemon lost: sub-agents whose turn ended in the last day, with no
/// report of that turn. Boot asks before it ends the turns the restart cut.
pub(crate) fn missing_reports(
    store: &FondationStore,
    state: &fondation_orchestrator::OrchestratorState,
    now_ms: i64,
) -> Vec<Ended> {
    state
        .subagent_cards
        .iter()
        .filter_map(|(child, card)| {
            let TurnItemKind::Subagent {
                status,
                ended_at_ms: Some(at),
                ..
            } = &card.kind
            else {
                return None;
            };
            let run_state = &state.threads.get(child)?.run_state;
            let over = matches!(
                run_state,
                RunState::Completed { .. } | RunState::Failed { .. } | RunState::Cancelled { .. }
            );
            if !over || now_ms - at > 24 * 3_600_000 {
                return None;
            }
            let ended = Ended {
                parent: card.thread_id.clone(),
                child: child.clone(),
                run_id: fondation_orchestrator::current_run_id(run_state)?.into(),
                outcome: status.clone(),
            };
            matches!(store.get_receipt(&ended.key()), Ok(None)).then_some(ended)
        })
        .collect()
}

/// The summary without a model: the failure, "Stopped.", or the answer of the turn cut short.
fn plain_summary(rt: &FondationRuntime, ended: &Ended) -> String {
    let state = rt.store.load_orchestrator_state().ok();
    match state
        .as_ref()
        .and_then(|s| s.threads.get(&ended.child))
        .map(|t| &t.run_state)
    {
        Some(RunState::Failed {
            message, run_id, ..
        }) if !message.trim().is_empty() && *run_id == ended.run_id => {
            cut(&format!("Failed: {}", message.trim()))
        }
        _ if ended.outcome == fondation_protocol::subagent_status::CANCELLED => {
            "Stopped.".to_string()
        }
        _ => last_answer(&rt.store, ended)
            .map(|t| cut(&t))
            .unwrap_or_else(|| "Finished without a written answer.".into()),
    }
}

/// Asks the titles model (Settings, Text generation model) for a short summary of `answer`.
/// `None`: generation is off, no instance can write it, or the model failed.
pub(crate) async fn summarize_with(
    rt: &FondationRuntime,
    runner: &Runner,
    child: &str,
    task: &str,
    answer: &str,
) -> Option<String> {
    let instance = rt
        .store
        .load_orchestrator_state()
        .ok()?
        .threads
        .get(child)?
        .provider_instance_id
        .clone();
    let setting = thread_titles::load_setting(rt);
    let configs = rt.store.list_provider_configs().unwrap_or_default();
    let target = thread_titles::resolve_target(&setting, &instance, &configs, |id| {
        rt.providers.get(id).map(|a| a.driver_kind().to_string())
    })?;
    let (env, _) = crate::secret_providers::provider_env_of(rt, &target.instance_id).await;
    let scratch = tempfile::tempdir().ok()?;
    let mut cmd =
        thread_titles::command_for(&target, summary_prompt(task, answer), env, scratch.path());
    if let Some(i) = cmd.args.iter().position(|a| a == "--system-prompt") {
        cmd.args[i + 1] = SUMMARY_SYSTEM.into();
    }
    let driver = cmd.driver;
    let text = match runner(cmd)
        .await
        .and_then(|o| thread_titles::answer_text(driver, &o))
    {
        Ok(t) => t,
        Err(e) => {
            tracing::info!(child_thread_id = %child, error = %e, "subagent_summary_failed");
            return None;
        }
    };
    let text = text.trim().trim_matches('"').trim();
    (!text.is_empty()).then(|| cut(text))
}

/// The prompt of the summary: the task, then the agent's final answer (its head, when long).
pub(crate) fn summary_prompt(task: &str, answer: &str) -> String {
    let head = |t: &str, n: usize| t.chars().take(n).collect::<String>();
    format!(
        "Summarize what this agent did and found in at most three short sentences, under {SUMMARY_MAX_CHARS} characters. \
         Say the outcome first. Plain text, no preamble, no markdown.\n\n\
         Task:\n{}\n\nThe agent's final answer:\n{}",
        head(task, 1_000),
        head(answer, 12_000)
    )
}

/// The report row, and for a coordinator its line for the next turn. Once per ended turn.
fn add_report(rt: &FondationRuntime, ended: &Ended, summary: String) {
    let Ended {
        parent,
        child,
        outcome,
        ..
    } = ended;
    if matches!(rt.store.get_receipt(&ended.key()), Ok(Some(_))) {
        return;
    }
    let state = rt.store.load_orchestrator_state().ok();
    let child_thread = state.as_ref().and_then(|s| s.threads.get(child).cloned());
    let r = rt.dispatch(CommandEnvelope {
        idempotency_key: ended.key(),
        command: OrchestrationCommand::AddSubagentReport {
            parent_thread_id: parent.clone(),
            child_thread_id: child.clone(),
            outcome: outcome.clone(),
            summary: summary.clone(),
        },
    });
    if let Err(e) = r {
        tracing::warn!(parent_thread_id = %parent, child_thread_id = %child, error = %e, "subagent_report_failed");
        return;
    }
    let is_coordinator = state
        .as_ref()
        .and_then(|s| s.threads.get(parent))
        .is_some_and(|t| !t.mode.is_normal());
    if is_coordinator {
        let title = child_thread.map(|t| t.title).unwrap_or_default();
        let line = format!("- {title} ({child}): {outcome}. {summary}");
        change_pending(&rt.store, parent, |r| r.lines.push(line));
    }
}

/// The task the child was given: its first message.
pub(crate) fn first_task(store: &FondationStore, child: &str) -> Option<String> {
    let page = store.get_thread_page(child, Some(40), 40).ok()?;
    page.items.iter().find_map(|i| match &i.kind {
        TurnItemKind::UserMessage { text, .. } if !text.trim().is_empty() => Some(text.clone()),
        _ => None,
    })
}

/// The text of the final answer of the ended turn, if any.
fn last_answer(store: &FondationStore, ended: &Ended) -> Option<String> {
    // The next turn may already have written rows after it: they are not this turn's answer.
    let page = store.get_thread_page(&ended.child, None, 200).ok()?;
    page.items.iter().rev().find_map(|i| match &i.kind {
        TurnItemKind::AssistantMessage {
            text,
            streaming: false,
        } if i.run_id == ended.run_id && !text.trim().is_empty() => Some(text.trim().to_string()),
        _ => None,
    })
}

/// At most [`SUMMARY_MAX_CHARS`], ended at the last sentence that fits when there is one.
pub(crate) fn cut(text: &str) -> String {
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if text.chars().count() <= SUMMARY_MAX_CHARS {
        return text;
    }
    let head: String = text.chars().take(SUMMARY_MAX_CHARS).collect();
    match head.rfind(['.', '!', '?']) {
        Some(i) if i > SUMMARY_MAX_CHARS / 3 => head[..=i].to_string(),
        _ => format!("{}…", head.trim_end()),
    }
}

/// The reports of sub-agents that ended since the coordinator's last turn, before its prompt.
/// They are forgotten once that turn runs ([`context_read`]): one that fails to start loses none.
pub(crate) fn take_context(
    store: &FondationStore,
    thread_id: &str,
    context: Option<String>,
) -> Option<String> {
    if !matches!(store.get_kv(&pending_key(thread_id)), Ok(Some(_))) {
        return context;
    }
    let list = change_pending(store, thread_id, |r| {
        r.given = r.lines.len();
        r.lines.clone()
    })
    .unwrap_or_default();
    if list.is_empty() {
        return context;
    }
    let reports = format!(
        "Sub-agents that finished since your last turn:\n{}",
        list.join("\n")
    );
    Some(match context {
        Some(c) => format!("{reports}\n\n---\n\n{c}"),
        None => format!("{reports}\n\n---\nNew message:"),
    })
}

/// A turn of `thread_id` runs: its agent has the reports [`take_context`] gave it.
pub(crate) fn context_read(store: &FondationStore, thread_id: &str) {
    if matches!(store.get_kv(&pending_key(thread_id)), Ok(Some(_))) {
        change_pending(store, thread_id, |r| {
            r.lines.drain(..r.given.min(r.lines.len()));
            r.given = 0;
        });
    }
}

/// The ACP agent `command` makes a coordinator: the one of the chat it turns into a coordinator,
/// or the one it moves a coordinator chat to.
fn acp_coordinator(
    rt: &FondationRuntime,
    state: &fondation_orchestrator::OrchestratorState,
    command: &OrchestrationCommand,
) -> Option<Arc<dyn ProviderAdapter>> {
    let instance = match command {
        OrchestrationCommand::SetThreadMode {
            thread_id,
            mode: fondation_protocol::ThreadMode::Coordinator,
        } => &state.threads.get(thread_id)?.provider_instance_id,
        OrchestrationCommand::SendTurn {
            thread_id,
            provider_instance_id: Some(next),
            ..
        }
        | OrchestrationCommand::UpdateThread {
            thread_id,
            provider_instance_id: Some(next),
            ..
        }
        | OrchestrationCommand::QueueTurn {
            thread_id,
            choices:
                TurnChoices {
                    provider_instance_id: Some(next),
                    ..
                },
            ..
        } => {
            let t = state.threads.get(thread_id)?;
            (!t.mode.is_normal() && t.provider_instance_id != *next).then_some(next)?
        }
        _ => return None,
    };
    rt.providers
        .get(instance)
        .filter(|a| a.driver_kind() == "acp")
}

/// Before a client's command that makes an ACP agent coordinate is decided: one nobody asked yet is
/// asked whether it takes HTTP MCP servers. Returns at its answer, not at the end of its model
/// list, and after [`ASK_TIMEOUT`] at the latest.
pub(crate) async fn ask_agent(rt: &FondationRuntime, command: &OrchestrationCommand) {
    let Some(adapter) = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|s| acp_coordinator(rt, &s, command))
    else {
        return;
    };
    let unknown = || adapter.capabilities().mcp_unchecked;
    if !unknown() {
        return;
    }
    let probe = tokio::spawn({
        let adapter = Arc::clone(&adapter);
        async move { adapter.refresh_models().await }
    });
    let answered = tokio::time::timeout(ASK_TIMEOUT, async {
        while unknown() && !probe.is_finished() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    if answered.is_err() || unknown() {
        tracing::info!(provider_instance_id = %adapter.instance_id(), "coordinator_agent_did_not_answer");
    }
}

/// Why this chat cannot become a coordinator, or move to that agent as one: an ACP agent that
/// takes no HTTP MCP server cannot reach the `fondation-agents` tools, and one that never
/// answered ([`ask_agent`]) may not.
pub(crate) fn mode_refusal(
    rt: &FondationRuntime,
    state: &fondation_orchestrator::OrchestratorState,
    command: &OrchestrationCommand,
) -> Option<String> {
    let adapter = acp_coordinator(rt, state, command)?;
    let caps = adapter.capabilities();
    let label = adapter.label();
    if caps.can_inject_mcp {
        None
    } else if caps.mcp_unchecked {
        Some(format!(
            "{label} did not answer, so Fondation cannot tell yet if it can run sub-agents. Check that it is installed and signed in, then try again."
        ))
    } else {
        Some(format!(
            "{label} cannot use Fondation's tools (it takes no HTTP MCP server), so it cannot run sub-agents.{}",
            if matches!(command, OrchestrationCommand::SetThreadMode { .. }) {
                ""
            } else {
                " To use it here, turn Coordinator Mode off first."
            }
        ))
    }
}

static TURN_LIMIT: AtomicUsize = AtomicUsize::new(MAX_TURNS_PER_ACCOUNT);

/// Slot id to the (thread, run) holding it, for one provider instance.
type SlotHolders = HashMap<u64, (String, String)>;

/// Running turns by provider instance (slot id to thread and run), and the signal a freed slot
/// (or a higher limit) sends.
struct Slots {
    running: Mutex<HashMap<String, SlotHolders>>,
    next_id: AtomicUsize,
    freed: Notify,
}

static SLOTS: LazyLock<Slots> = LazyLock::new(|| Slots {
    running: Mutex::new(HashMap::new()),
    next_id: AtomicUsize::new(1),
    freed: Notify::new(),
});

/// A waiting turn looks again this often: a run stopped while its provider kept the turn open
/// gives its slot back then, with no signal.
const SLOT_RECHECK: Duration = Duration::from_secs(2);

/// The two limits of Settings (#12): children per coordinator chat, turns per account. Read at
/// start and after each save; turns that wait try again at once.
pub(crate) fn apply_limits(s: &ServerSettings) {
    fondation_orchestrator::set_max_running_children(s.coordinator_max_children as usize);
    TURN_LIMIT.store((s.max_turns_per_account as usize).max(1), Ordering::Relaxed);
    SLOTS.freed.notify_waiters();
}

/// After a restart, or a higher limit: the free places go to the sub-agents that wait to start.
pub(crate) fn release_waiting(rt: &Arc<FondationRuntime>) {
    let r = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("release_subagents_{}", uuid::Uuid::now_v7().simple()),
        command: OrchestrationCommand::ReleaseSubagents {},
    });
    if let Err(e) = r {
        tracing::warn!(error = %e, "subagents_not_released");
    }
}

/// One running-turn slot of a provider account, given back when dropped.
pub(crate) struct AccountSlot {
    provider: String,
    id: u64,
}

impl Drop for AccountSlot {
    fn drop(&mut self) {
        if let Some(m) = SLOTS.running.lock().get_mut(&self.provider) {
            m.remove(&self.id);
        }
        SLOTS.freed.notify_waiters();
    }
}

/// A slot for `thread`'s run `run` when the account has one free. With `rt`, slots of runs that
/// ended (stopped or failed while their provider kept the turn open) are given back first.
pub(crate) fn try_slot(
    rt: Option<&FondationRuntime>,
    provider: &str,
    thread: &str,
    run: &str,
) -> Option<AccountSlot> {
    let mut running = SLOTS.running.lock();
    let held = running.entry(provider.to_string()).or_default();
    let limit = TURN_LIMIT.load(Ordering::Relaxed);
    if held.len() >= limit
        && let Some(state) = rt.and_then(|rt| rt.store.load_orchestrator_state().ok())
    {
        held.retain(|_, (t, r)| {
            state.threads.get(t).is_some_and(|ts| {
                fondation_orchestrator::thread_is_working(&ts.run_state)
                    && fondation_orchestrator::current_run_id(&ts.run_state) == Some(r.as_str())
            })
        });
    }
    if held.len() >= limit {
        return None;
    }
    let id = SLOTS.next_id.fetch_add(1, Ordering::Relaxed) as u64;
    held.insert(id, (thread.to_string(), run.to_string()));
    Some(AccountSlot {
        provider: provider.to_string(),
        id,
    })
}

/// One of the account's running-turn slots, held for the whole turn. A turn past the limit
/// waits here for a slot (owner decision 4).
pub(crate) async fn account_slot(
    rt: Option<&FondationRuntime>,
    provider_instance_id: &str,
    thread_id: &str,
    run_id: &str,
) -> AccountSlot {
    loop {
        let freed = SLOTS.freed.notified();
        tokio::pin!(freed);
        freed.as_mut().enable();
        if let Some(slot) = try_slot(rt, provider_instance_id, thread_id, run_id) {
            return slot;
        }
        let _ = tokio::time::timeout(SLOT_RECHECK, freed).await;
    }
}

/// [`account_slot`] for a thread's turn: while it waits, a sub-agent's card says "Waiting for a
/// slot".
pub(crate) async fn turn_slot(
    rt: &FondationRuntime,
    provider_instance_id: &str,
    thread_id: &str,
    run_id: &str,
) -> AccountSlot {
    // A coordinator chat, the main chat (#28) included, answers while every slot of the account
    // is taken, by its own sub-agents for example, and takes none.
    let coordinates = rt.store.load_orchestrator_state().is_ok_and(|s| {
        s.threads
            .get(thread_id)
            .is_some_and(|t| !t.mode.is_normal())
    });
    if coordinates || thread_id == fondation_protocol::main_chat::MAIN_CHAT_ID {
        return AccountSlot {
            provider: String::new(),
            id: 0,
        };
    }
    if let Some(slot) = try_slot(Some(rt), provider_instance_id, thread_id, run_id) {
        return slot;
    }
    tracing::info!(provider = %provider_instance_id, thread_id = %thread_id, "provider_turn_waits_for_account_slot");
    let mark = |waiting: bool| {
        let _ = rt.dispatch(CommandEnvelope {
            idempotency_key: format!(
                "slot_wait_{thread_id}_{waiting}_{}",
                uuid::Uuid::now_v7().simple()
            ),
            command: OrchestrationCommand::MarkAccountSlotWait {
                thread_id: thread_id.to_string(),
                waiting,
            },
        });
    };
    mark(true);
    let slot = account_slot(Some(rt), provider_instance_id, thread_id, run_id).await;
    mark(false);
    slot
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_long_answer_is_cut_at_a_sentence() {
        let short = "All 12 tests pass.";
        assert_eq!(cut(short), short);
        let first = format!("{}.", "Word ".repeat(40).trim());
        let long = format!("{first} {}", "x".repeat(500));
        assert_eq!(cut(&long), first, "ends at the last sentence that fits");
        let one = "y".repeat(600);
        let c = cut(&one);
        assert!(c.ends_with('…'));
        assert_eq!(c.chars().count(), SUMMARY_MAX_CHARS + 1);
    }

    #[test]
    fn reports_reach_the_next_turn_once() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        store
            .put_kv(
                &pending_key("t1"),
                &serde_json::json!(["- Fix tests (c1): completed. Done."]),
                0,
            )
            .unwrap();
        let ctx = take_context(&store, "t1", None).unwrap();
        assert!(ctx.starts_with("Sub-agents that finished since your last turn:"));
        assert!(ctx.contains("Fix tests (c1): completed. Done."));
        // That turn did not start: the next one gets the report too, with one that came meanwhile.
        change_pending(&store, "t1", |r| {
            r.lines.push("- Map it (c2): failed.".into())
        });
        let ctx = take_context(&store, "t1", None).unwrap();
        assert!(ctx.contains("Fix tests (c1)") && ctx.contains("Map it (c2)"));
        change_pending(&store, "t1", |r| {
            r.lines.push("- Late (c3): completed.".into())
        });
        context_read(&store, "t1");
        let ctx = take_context(&store, "t1", None).unwrap();
        assert!(!ctx.contains("Fix tests (c1)") && ctx.contains("Late (c3)"));
        context_read(&store, "t1");
        assert_eq!(take_context(&store, "t1", None), None, "given once");
        assert_eq!(
            take_context(&store, "t1", Some("replay".into())).as_deref(),
            Some("replay")
        );
    }

    #[tokio::test]
    async fn an_account_runs_at_most_its_limit_of_turns() {
        let mut held = Vec::new();
        for _ in 0..MAX_TURNS_PER_ACCOUNT {
            held.push(account_slot(None, "test-acct-six", "t", "r").await);
        }
        let seventh = tokio::time::timeout(
            std::time::Duration::from_millis(50),
            account_slot(None, "test-acct-six", "t", "r"),
        )
        .await;
        assert!(seventh.is_err(), "the seventh turn waits");
        // A freed slot lets a waiting turn go.
        let waiting = tokio::spawn(account_slot(None, "test-acct-six", "t", "r"));
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        assert!(!waiting.is_finished());
        held.pop();
        let got = tokio::time::timeout(std::time::Duration::from_secs(2), waiting).await;
        assert!(got.is_ok(), "the freed slot went to the waiting turn");
        // Another account is not held by the first.
        let _other = account_slot(None, "test-acct-other", "t", "r").await;
    }

    #[test]
    fn the_summary_prompt_holds_the_task_and_the_answer() {
        let p = summary_prompt("Fix the login tests", "All 12 tests pass now.");
        assert!(p.contains("Fix the login tests"));
        assert!(p.contains("All 12 tests pass now."));
        assert!(p.contains("under 400 characters"));
    }
}

#[cfg(test)]
#[path = "coordinator_report_tests.rs"]
mod report_tests;
