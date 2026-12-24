//! Glue between `fondation-bots` and the daemon runtime (SPEC bots sections 2, 7 and 12).
//!
//! - `install` builds the `BotsRuntime` once, starts its supervisor and returns the `/api/bots`
//!   routes and `POST /mcp/computer/{thread_id}`, merged by `build_router` inside the local guard
//!   (Host, Origin and API token checks, Fondation Connect included).
//! - `RuntimeBotHost` runs bot turns, cards and reports on ordinary threads through `dispatch`.
//! - `intercept` turns a message the user types in a bot home thread into an inbox entry.
//! - `session_for` adds `fondation-computer` and the turn's system notes to home threads only,
//!   with a bearer token of that home thread alone (SPEC section 12).
//! - `resolve_card` hands a bot card answer to the waiting tool call, never to the adapter.
//! - `bots_gate` guards the `/api/bots` routes: writes need `orchestration:operate`, and the
//!   ones that widen what a bot may do need the API token even on loopback (the apps send it).
//!   Always on (SEC1: the guard needs the token for every local write too). A request through
//!   the Fondation Connect tunnel is accepted without it.

use fondation_bots::coded::Coded;
use fondation_bots::error_codes as codes;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Weak};

use axum::Router;
use axum::extract::{Request, State};
use axum::http::{Method, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use fondation_bots::api::RuntimeInboxSink;
use fondation_bots::computer::gateway::SupervisorToolGate;
use fondation_bots::computer::{
    HelperClient, HelperError, HelperRequest, HelperResponse, helper_client_from_env, mcp,
};
use fondation_bots::engine_native::{
    ClientFactory, NativeEngine, NativeEngineDeps, default_client_factory,
};
use fondation_bots::guard::{is_bot_home_thread, is_bot_project};
use fondation_bots::{
    Approvals, Bot, BotEngine, BotEvent, BotHost, BotMode, BotPaths, BotStore, BotSupervisor,
    BotsRuntime, CardAnswer, CardRequest, HomeTurn, InboxOrigin, InboxSource, McpTokens,
    NewInboxEntry, ProviderEngine, PushOutcome, ScreenSlots, SupervisorConfig, TurnEngine,
    TurnPoll, bots_router,
};
use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{
    ApprovalDecision, AuthScope, CommandEnvelope, CommandReceipt, DomainEvent, InteractionMode,
    OrchestrationCommand, PreviewTarget, RunState, TurnItem, TurnItemKind,
};
use fondation_providers::{SessionMcp, SessionMcpServer};
use parking_lot::Mutex;

use crate::local_guard;
use crate::{FondationRuntime, managed_policy, now_ms};

/// Project id prefix of the hidden project holding each bot's home thread.
pub const BOT_PROJECT_PREFIX: &str = "prj_bot_";
/// Idempotency key prefix of the turns a bot engine starts itself. Only a name: those turns go
/// through `dispatch_bot_runtime`, which `intercept` lets through; a client key with this prefix
/// is intercepted like any other.
const BOT_TURN_KEY_PREFIX: &str = "bot_turn_";
/// Refusal of such a request (401, like the guard's own token refusal).
pub const LOCAL_TOKEN_REFUSED: &str =
    "This bot action needs the Fondation API token (Authorization: Bearer), even on this Mac.";
/// Refusal of a bot write on a connection without `orchestration:operate` (403).
pub const OPERATE_REFUSED: &str = "This connection cannot change bots.";
const DAEMON_GONE: &str = "daemon_unavailable";
/// Path of a bot turn's primary Fondation MCP server, followed by its home thread id. What the
/// bot launches or schedules through it is tagged with the bot (C-1).
pub const BOT_MCP_PREFIX: &str = "/mcp/bot/";
/// `link_origin` of a thread a bot turn launched through its MCP server, followed by the bot
/// id. The end of the turn, a stop and the bot's removal cancel it.
pub const BOT_SPAWN_ORIGIN: &str = "bot_spawn:";
/// Id prefix of a scheduled task a bot made: `sch_bot.<bot id>.<uuid>` (a bot id has no dot).
/// A stop and the bot's removal disable it and cancel the threads it runs in (their
/// `link_origin` is `schedule:<task id>`).
pub const BOT_TASK_PREFIX: &str = "sch_bot.";

tokio::task_local! {
    /// The bot whose turn makes the MCP call in progress (`/mcp/bot/{home thread}`).
    static CALLING_BOT: String;
}

/// The bot whose turn makes the MCP call in progress, if any (read by `mcp_bridge`).
pub fn calling_bot() -> Option<String> {
    CALLING_BOT.try_with(Clone::clone).ok()
}

/// Runs `f` as an MCP call of `bot_id`'s turn.
pub async fn as_calling_bot<F: std::future::Future>(bot_id: String, f: F) -> F::Output {
    CALLING_BOT.scope(bot_id, f).await
}

/// `link_origin` of a thread launched by `bot_id`'s turn.
pub fn spawn_origin(bot_id: &str) -> String {
    format!("{BOT_SPAWN_ORIGIN}{bot_id}")
}

/// A new scheduled task id for `bot_id`.
pub fn bot_task_id(bot_id: &str) -> String {
    format!(
        "{BOT_TASK_PREFIX}{bot_id}.{}",
        uuid::Uuid::now_v7().simple()
    )
}

/// The bot that made the scheduled task `task_id`, if a bot did.
pub fn bot_of_task(task_id: &str) -> Option<&str> {
    let (bot, _) = task_id.strip_prefix(BOT_TASK_PREFIX)?.split_once('.')?;
    fondation_bots::paths::valid_bot_id(bot).then_some(bot)
}

/// The bot named by a `link_origin`: a thread its turn launched, or one a task it made runs in.
pub(crate) fn bot_of_origin(origin: &str) -> Option<&str> {
    origin
        .strip_prefix(BOT_SPAWN_ORIGIN)
        .or_else(|| origin.strip_prefix("schedule:").and_then(bot_of_task))
}

/// Notes a run a bot turn started on a thread it did not create (message, queue, a task run
/// now, a delegated task under another thread): the cascade of that bot cancels it while it is
/// the thread's run. `run_id` `None`: the thread's run at cascade time.
pub fn note_bot_run(rt: &FondationRuntime, bot_id: &str, thread_id: &str, run_id: Option<&str>) {
    if let Some(host) = rt.bot_host() {
        host.spawned_runs
            .lock()
            .entry(bot_id.to_string())
            .or_default()
            .push((thread_id.to_string(), run_id.map(str::to_string)));
    }
}

fn bot_project_id(bot_id: &str) -> String {
    format!(
        "{BOT_PROJECT_PREFIX}{}",
        bot_id.strip_prefix("bot_").unwrap_or(bot_id)
    )
}

fn new_key(kind: &str, id: &str) -> String {
    format!("{kind}_{id}_{}", uuid::Uuid::now_v7().simple())
}

/// Run id of a turn that is still going on the thread.
fn active_run_id(state: &RunState) -> Option<&str> {
    match state {
        RunState::Starting { run_id, .. }
        | RunState::Running { run_id, .. }
        | RunState::AwaitingInput { run_id, .. }
        | RunState::Compacting { run_id, .. }
        | RunState::PausedUsageLimit { run_id, .. }
        | RunState::AwaitingCheckpoint { run_id, .. } => Some(run_id),
        RunState::Idle
        | RunState::Completed { .. }
        | RunState::Cancelled { .. }
        | RunState::Failed { .. } => None,
    }
}

/// Run id of any run state (ongoing or finished).
fn any_run_id(state: &RunState) -> Option<&str> {
    match state {
        RunState::Completed { run_id, .. }
        | RunState::Cancelled { run_id }
        | RunState::Failed { run_id, .. } => Some(run_id),
        other => active_run_id(other),
    }
}

/// Run a report belongs to: the current or last run of the thread, else the last item's run,
/// else a new one (never an empty id).
pub(crate) fn report_run_id(rt: &FondationRuntime, thread_id: &str) -> String {
    let page = rt.store.get_thread_page(thread_id, None, 1).ok();
    page.as_ref()
        .and_then(|p| {
            any_run_id(&p.thread.run_state)
                .map(str::to_string)
                .or_else(|| {
                    p.items
                        .last()
                        .map(|i| i.run_id.clone())
                        .filter(|r| !r.is_empty())
                })
        })
        .unwrap_or_else(|| format!("run_{}", uuid::Uuid::now_v7().simple()))
}

/// A run a bot turn started on a thread it did not create: thread id, run id (`None`: the
/// thread's run at cascade time).
type NotedRun = (String, Option<String>);

/// `BotHost` over the daemon: every operation is an orchestration command on the home thread.
pub struct RuntimeBotHost {
    rt: Weak<FondationRuntime>,
    /// System notes of the next turn of each home thread, taken by `session_for`.
    notes: Mutex<HashMap<String, Vec<String>>>,
    /// Home threads whose next turn runs a webhook-origin entry (`start_home_turn_from` with
    /// `InboxOrigin::Webhook`): `session_for_turn` gives it `fondation-computer` alone (Ruling
    /// I10, C-3).
    webhook_turns: Mutex<HashSet<String>>,
    /// Always on; tests that dispatch in process, outside any request, turn it off.
    local_token: AtomicBool,
    /// Runs each bot's turns started on threads they did not create (`note_bot_run`).
    spawned_runs: Mutex<HashMap<String, Vec<NotedRun>>>,
}

impl RuntimeBotHost {
    pub fn new(rt: &Arc<FondationRuntime>) -> Self {
        Self {
            rt: Arc::downgrade(rt),
            notes: Mutex::default(),
            webhook_turns: Mutex::default(),
            local_token: AtomicBool::new(true),
            spawned_runs: Mutex::default(),
        }
    }

    /// Whether loopback requests need the API token for the bot actions that widen a bot.
    pub(crate) fn local_token_required(&self) -> bool {
        self.local_token.load(Ordering::SeqCst)
    }

    #[cfg(test)]
    pub(crate) fn set_local_token_required(&self, on: bool) {
        self.local_token.store(on, Ordering::SeqCst);
    }

    fn rt(&self) -> Result<Arc<FondationRuntime>, String> {
        self.rt.upgrade().ok_or_else(|| DAEMON_GONE.to_string())
    }

    fn take_notes(&self, thread_id: &str) -> Vec<String> {
        self.notes.lock().remove(thread_id).unwrap_or_default()
    }

    fn ensure_project(
        rt: &Arc<FondationRuntime>,
        bot: &Bot,
        work_dir: &Path,
    ) -> Result<String, String> {
        let project_id = bot_project_id(&bot.id);
        let state = rt
            .store
            .load_orchestrator_state()
            .map_err(|e| e.to_string())?;
        if state.projects.contains_key(&project_id) {
            return Ok(project_id);
        }
        rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: new_key("bot_project", &bot.id),
            command: OrchestrationCommand::CreateProject {
                project_id: project_id.clone(),
                name: bot.name.clone(),
                root_path: work_dir.to_string_lossy().into_owned(),
            },
        })?;
        Ok(project_id)
    }
}

/// Provider instance and model of a bot's home thread: a native bot's turns run on the hidden
/// native adapter (`bots_native`).
fn provider_of(engine: &BotEngine) -> (&str, &str) {
    match engine {
        BotEngine::Provider {
            provider_instance_id,
            model,
        } => (provider_instance_id, model),
        BotEngine::Native { model, .. } => (crate::bots_native::NATIVE_INSTANCE_ID, model),
    }
}

impl BotHost for RuntimeBotHost {
    fn create_home_thread(&self, bot: &Bot, work_dir: &Path) -> Result<String, String> {
        let rt = self.rt()?;
        let (provider, model) = provider_of(&bot.engine);
        let project_id = Self::ensure_project(&rt, bot, work_dir)?;
        let thread_id = format!("thr_{}", uuid::Uuid::now_v7().simple());
        rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: new_key("bot_thread", &bot.id),
            command: OrchestrationCommand::CreateThread {
                thread_id: thread_id.clone(),
                project_id,
                title: bot.name.clone(),
                provider_instance_id: provider.to_string(),
                model_id: Some(model.to_string()),
                runtime_mode: managed_policy::clamp_runtime_mode(bot.mode.runtime_mode()),
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: Some(format!("bot:{}", bot.id)),
                is_side_chat: false,
            },
        })?;
        Ok(thread_id)
    }

    fn set_thread_engine(
        &self,
        thread_id: &str,
        mode: BotMode,
        engine: &BotEngine,
    ) -> Result<(), String> {
        let rt = self.rt()?;
        let (provider, model) = provider_of(engine);
        let (provider, model) = (Some(provider.to_string()), Some(model.to_string()));
        // The bots' own work: never refused for want of a client token (C-2).
        rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: new_key("bot_engine", thread_id),
            command: OrchestrationCommand::UpdateThread {
                thread_id: thread_id.to_string(),
                title: None,
                provider_instance_id: provider,
                model_id: model,
                runtime_mode: Some(managed_policy::clamp_runtime_mode(mode.runtime_mode())),
                interaction_mode: None,
                pinned: None,
                group_name: None,
                project_id: None,
            },
        })
        .map(|_| ())
    }

    fn archive_thread(&self, thread_id: &str) -> Result<(), String> {
        let rt = self.rt()?;
        rt.dispatch(CommandEnvelope {
            idempotency_key: new_key("bot_archive", thread_id),
            // The only archive of a home thread: `ArchiveThread` refuses it.
            command: OrchestrationCommand::ArchiveBotHomeThread {
                thread_id: thread_id.to_string(),
            },
        })
        .map(|_| ())
    }

    fn start_home_turn(&self, turn: HomeTurn) -> Result<(), String> {
        self.start_home_turn_from(turn, InboxOrigin::Local)
    }

    fn start_home_turn_from(&self, turn: HomeTurn, origin: InboxOrigin) -> Result<(), String> {
        let rt = self.rt()?;
        let thread_id = turn.thread_id.clone();
        self.notes
            .lock()
            .insert(thread_id.clone(), turn.system_notes);
        // The typed origin of the entry, never the text: a body that opens with the webhook
        // preamble changes nothing.
        if origin == InboxOrigin::Webhook {
            self.webhook_turns.lock().insert(thread_id.clone());
        } else {
            self.webhook_turns.lock().remove(&thread_id);
        }
        // The bots runtime path: `intercept` never sends the engine's own turn to the inbox.
        let sent = rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("{BOT_TURN_KEY_PREFIX}{}", turn.run_id),
            command: OrchestrationCommand::SendTurn {
                thread_id: thread_id.clone(),
                run_id: turn.run_id,
                text: turn.text,
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                // On every turn: a webhook turn runs Supervised, and the thread keeps the last
                // mode sent, so the next local turn must send the bot's own mode back.
                runtime_mode: Some(managed_policy::clamp_runtime_mode(turn.mode.runtime_mode())),
                interaction_mode: None,
                model_options: None,
                sender: turn.sender,
            },
        });
        if let Err(e) = sent {
            self.notes.lock().remove(&thread_id);
            self.webhook_turns.lock().remove(&thread_id);
            return Err(e);
        }
        Ok(())
    }

    fn poll_turn(&self, thread_id: &str, run_id: &str) -> TurnPoll {
        let Ok(rt) = self.rt() else {
            return TurnPoll::Failed {
                code: DAEMON_GONE.into(),
            };
        };
        let page = match rt.store.get_thread_page(thread_id, None, 40) {
            Ok(p) => p,
            Err(e) => {
                tracing::warn!(error = %e, "bot_home_thread_read_failed");
                return TurnPoll::Running;
            }
        };
        let report = || {
            page.items.iter().rev().find_map(|i| match &i.kind {
                TurnItemKind::AssistantMessage {
                    text,
                    streaming: false,
                } if i.run_id == run_id => Some(text.clone()),
                _ => None,
            })
        };
        match &page.thread.run_state {
            RunState::Completed { run_id: r, .. } if r == run_id => {
                TurnPoll::Done { report: report() }
            }
            RunState::Failed {
                run_id: r, code, ..
            } if r == run_id => TurnPoll::Failed { code: code.clone() },
            RunState::Cancelled { run_id: r } if r == run_id => TurnPoll::Cancelled,
            RunState::PausedUsageLimit {
                run_id: r,
                reset_at_ms,
                ..
            } if r == run_id => TurnPoll::WaitingQuota {
                reset_at_ms: *reset_at_ms,
            },
            _ => TurnPoll::Running,
        }
    }

    fn current_run_id(&self, thread_id: &str) -> Option<String> {
        let rt = self.rt().ok()?;
        let page = rt.store.get_thread_page(thread_id, None, 1).ok()?;
        active_run_id(&page.thread.run_state).map(str::to_string)
    }

    /// Called when a turn is cancelled (global stop, bot removal, pause, limit) and at the end of
    /// every turn: stops the home run if it still goes, then every live thread of the bot's
    /// project that descends from the home thread (subagents, forks and their children), so
    /// none keeps running shell or MCP tools after the turn (I6).
    fn cancel_turn(&self, thread_id: &str) {
        let Ok(rt) = self.rt() else { return };
        // The turn's bot: what it launched (`BOT_SPAWN_ORIGIN`) and the runs it started on
        // other threads stop with the turn (C-1).
        let bot_id = rt
            .bots()
            .and_then(|b| b.store.bot_by_home_thread(thread_id).ok().flatten())
            .map(|b| b.id);
        let spawn = bot_id.as_deref().map(spawn_origin);
        let runs = bot_id
            .as_deref()
            .and_then(|b| self.spawned_runs.lock().remove(b))
            .unwrap_or_default();
        let targets = match rt.store.load_orchestrator_state() {
            Ok(state) => {
                let mut t =
                    threads_to_cancel(&state, Some(thread_id), |o| spawn.as_deref() == Some(o));
                add_noted_runs(&state, &runs, &mut t);
                t
            }
            Err(e) => {
                tracing::warn!(error = %e, "bot_turn_threads_read_failed");
                vec![thread_id.to_string()]
            }
        };
        cancel_threads(&rt, &targets);
    }

    fn post_report(&self, thread_id: &str, text: &str) {
        let Ok(rt) = self.rt() else { return };
        let now = now_ms();
        rt.dispatch_provider_item(TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: thread_id.to_string(),
            run_id: report_run_id(&rt, thread_id),
            ordinal: rt.next_ordinal(thread_id),
            created_at_ms: now,
            updated_at_ms: now,
            kind: TurnItemKind::AssistantMessage {
                text: text.to_string(),
                streaming: false,
            },
        });
    }

    fn open_card(&self, card: &CardRequest) -> Result<(), String> {
        let rt = self.rt()?;
        let run_id = self
            .current_run_id(&card.thread_id)
            .ok_or_else(|| "no_running_turn".to_string())?;
        // The capture file stays in the bot folder: clients load it through the bot route.
        let preview_path = card.preview_path.as_ref().map(|_| {
            format!(
                "/api/bots/{}/cards/{}/preview",
                card.bot_id, card.request_id
            )
        });
        let now = now_ms();
        let item = TurnItem {
            id: format!("itm_{}", card.request_id),
            thread_id: card.thread_id.clone(),
            run_id: run_id.clone(),
            ordinal: rt.next_ordinal(&card.thread_id),
            created_at_ms: now,
            updated_at_ms: now,
            kind: TurnItemKind::ApprovalRequest {
                request_id: card.request_id.clone(),
                title: card.title.clone(),
                command: Some(card.detail.clone()),
                hook_digest: None,
                subagent_name: Some(card.bot_name.clone()),
                decision: None,
                preview_target: preview_path
                    .as_ref()
                    .and(card.preview_target)
                    .map(PreviewTarget),
                preview_path,
            },
        };
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("req_{}", card.request_id),
            command: OrchestrationCommand::ProviderRequestOpened {
                thread_id: card.thread_id.clone(),
                run_id,
                item,
            },
        })
        .map(|_| ())
    }

    fn close_card(&self, thread_id: &str, request_id: &str, answer: CardAnswer) {
        let feedback = match answer {
            CardAnswer::Timeout => "timeout",
            CardAnswer::Stopped => "stopped",
            // Answered by the user: the card already carries the decision.
            CardAnswer::Once | CardAnswer::Session | CardAnswer::Deny => return,
        };
        let Ok(rt) = self.rt() else { return };
        // The bots' own work: never refused for want of a client token (C-2).
        if let Err(e) = rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("bot_close_{request_id}"),
            command: OrchestrationCommand::RespondApproval {
                thread_id: thread_id.to_string(),
                request_id: request_id.to_string(),
                decision: ApprovalDecision::Deny {
                    feedback: Some(feedback.into()),
                },
            },
        }) {
            tracing::warn!(error = %e, "bot_card_close_failed");
        }
    }

    fn show(
        &self,
        thread_id: &str,
        tool: &str,
        args: serde_json::Value,
    ) -> fondation_bots::host::ShowFuture {
        crate::artifacts::show_for_bot(self.rt(), thread_id, tool, args)
    }

    fn request_secret(
        &self,
        thread_id: &str,
        args: serde_json::Value,
    ) -> fondation_bots::host::ShowFuture {
        crate::secret_mcp::request_for_bot(self.rt(), thread_id, &args)
    }

    fn publish(&self, ev: BotEvent) {
        let Ok(rt) = self.rt() else { return };
        // A stop, a pause and a removal end what the bot left behind (C-1): its scheduled
        // tasks are disabled, and the threads it launched or its tasks run in are cancelled.
        match &ev {
            BotEvent::Stopped { stopped: true } => self.stop_bot_work(&rt, None),
            BotEvent::Updated {
                bot_id,
                status: fondation_bots::BotStatus::Paused | fondation_bots::BotStatus::Stopped,
                ..
            }
            | BotEvent::Deleted { bot_id } => self.stop_bot_work(&rt, Some(bot_id)),
            _ => {}
        }
        let ev = match ev {
            BotEvent::Updated {
                bot_id,
                status,
                status_reason,
            } => DomainEvent::BotUpdated {
                bot_id,
                status: serde_json::to_value(status)
                    .ok()
                    .and_then(|v| v.as_str().map(str::to_string))
                    .unwrap_or_default(),
                status_reason,
            },
            BotEvent::Journal { bot_id, entry } => DomainEvent::BotJournal {
                bot_id,
                entry: serde_json::to_value(entry).unwrap_or_default(),
            },
            BotEvent::Stopped { stopped } => DomainEvent::BotsStopped { stopped },
            BotEvent::ScreenHolder { bot_id } => DomainEvent::BotsScreen { bot_id },
            BotEvent::Deleted { bot_id } => DomainEvent::BotDeleted { bot_id },
        };
        // Sequence 0: live only, never in the event log.
        let _ = rt.events_tx.send((0, ev));
    }
}

/// Threads `cancel_turn` stops for the home thread `home`: the home thread when its run still
/// goes, then the live threads of its `prj_bot_` project whose parent chain leads back to it.
/// A side chat the user opened (and what descends from it) is the user's, not the bot's: it
/// stays.
fn threads_to_cancel(
    state: &OrchestratorState,
    home: Option<&str>,
    origin_matches: impl Fn(&str) -> bool,
) -> Vec<String> {
    // Roots: the home thread and the threads whose `link_origin` names the bot, any project.
    let mut roots: HashSet<&str> = state
        .threads
        .values()
        .filter(|t| t.link_origin.as_deref().is_some_and(&origin_matches))
        .map(|t| t.id.as_str())
        .collect();
    if let Some(home) = home {
        roots.insert(home);
    }
    let under_a_root = |start: &fondation_protocol::ThreadSummary| {
        let mut at = start;
        // A parent chain is short; the bound only guards against a cycle.
        for _ in 0..64 {
            if at.is_side_chat {
                return false;
            }
            match at.parent_thread_id.as_deref() {
                Some(p) if roots.contains(p) => return true,
                Some(p) => match state.threads.get(p) {
                    Some(parent) => at = parent,
                    None => return false,
                },
                None => return false,
            }
        }
        false
    };
    let mut out = Vec::new();
    match home.map(|h| (h, state.threads.get(h))) {
        Some((h, None)) => out.push(h.to_string()),
        Some((h, Some(t))) if active_run_id(&t.run_state).is_some() => out.push(h.to_string()),
        _ => {}
    }
    let mut live: Vec<&fondation_protocol::ThreadSummary> = state
        .threads
        .values()
        .filter(|t| {
            Some(t.id.as_str()) != home
                && active_run_id(&t.run_state).is_some()
                && (roots.contains(t.id.as_str()) || under_a_root(t))
        })
        .collect();
    live.sort_by(|a, b| a.id.cmp(&b.id));
    out.extend(live.into_iter().map(|t| t.id.clone()));
    out
}

/// Adds to `targets` each noted run (`note_bot_run`) still the run of its thread.
fn add_noted_runs(state: &OrchestratorState, runs: &[NotedRun], targets: &mut Vec<String>) {
    for (tid, run) in runs {
        let current = state
            .threads
            .get(tid)
            .and_then(|t| active_run_id(&t.run_state));
        let still = match (current, run.as_deref()) {
            (Some(c), Some(r)) => c == r,
            (Some(_), None) => true,
            (None, _) => false,
        };
        if still && !targets.contains(tid) {
            targets.push(tid.clone());
        }
    }
}

fn cancel_threads(rt: &Arc<FondationRuntime>, targets: &[String]) {
    for tid in targets {
        if let Err(e) = rt.dispatch(CommandEnvelope {
            idempotency_key: new_key("bot_cancel", tid),
            command: OrchestrationCommand::CancelRun {
                thread_id: tid.clone(),
                reason: "bot_cancel".into(),
            },
        }) {
            tracing::warn!(error = %e, "bot_turn_cancel_failed");
        }
    }
}

impl RuntimeBotHost {
    /// A stop (`bot_id` `None`: every bot), a pause or a removal: disables the bot's scheduled
    /// tasks and cancels the threads it launched or its tasks run in, with their subthreads,
    /// and the runs it started on other threads (C-1).
    fn stop_bot_work(&self, rt: &Arc<FondationRuntime>, bot_id: Option<&str>) {
        let ours = |b: &str| bot_id.is_none_or(|id| id == b);
        match rt.store.list_scheduled_tasks() {
            Ok(tasks) => {
                for mut task in tasks {
                    if task.enabled && bot_of_task(&task.id).is_some_and(ours) {
                        task.enabled = false;
                        match rt.store.upsert_scheduled_task(&task, now_ms()) {
                            Ok(()) => tracing::info!("bot_scheduled_task_disabled"),
                            Err(e) => {
                                tracing::warn!(error = %e, "bot_scheduled_task_disable_failed");
                            }
                        }
                    }
                }
            }
            Err(e) => tracing::warn!(error = %e, "bot_scheduled_tasks_read_failed"),
        }
        let runs: Vec<NotedRun> = {
            let mut noted = self.spawned_runs.lock();
            match bot_id {
                Some(id) => noted.remove(id).unwrap_or_default(),
                None => noted.drain().flat_map(|(_, r)| r).collect(),
            }
        };
        match rt.store.load_orchestrator_state() {
            Ok(state) => {
                let mut targets =
                    threads_to_cancel(&state, None, |o| bot_of_origin(o).is_some_and(ours));
                add_noted_runs(&state, &runs, &mut targets);
                cancel_threads(rt, &targets);
            }
            Err(e) => tracing::warn!(error = %e, "bot_turn_threads_read_failed"),
        }
    }
}

/// `POST /mcp/bot/{home thread}`: the primary Fondation MCP server for a bot turn. Same tools
/// as `/mcp`, run as calls of that bot, so what they launch or schedule carries its tag (C-1).
/// A body or path axum cannot read gets a bots error JSON with a fixed text (`Coded`), never
/// axum's text, which can quote the body.
async fn bot_mcp(
    State(rt): State<Arc<FondationRuntime>>,
    Coded(axum::extract::Path(thread_id)): Coded<axum::extract::Path<String>>,
    headers: axum::http::HeaderMap,
    Coded(body): Coded<axum::Json<fondation_mcp::JsonRpcReq>>,
) -> Response {
    // The home thread's agent token (SEC1), or the API token.
    let app = local_guard::current_request_auth().is_some_and(|a| a.counts_as_token());
    if !app && !crate::agent_tokens::authorized(&headers, &thread_id) {
        return crate::agent_tokens::unauthorized();
    }
    let bot = rt
        .bots()
        .and_then(|b| b.store.bot_by_home_thread(&thread_id).ok().flatten());
    let Some(bot) = bot else {
        return refusal(
            StatusCode::NOT_FOUND,
            codes::NOT_FOUND,
            "No bot has this home thread.",
        );
    };
    let state = fondation_mcp::McpState {
        bridge: Arc::new(crate::mcp_bridge::RuntimeMcpBridge {
            rt: Arc::clone(&rt),
        }),
    };
    let call = as_calling_bot(bot.id, fondation_mcp::handle_mcp(State(state), body));
    if app {
        call.await.into_response()
    } else {
        crate::agent_tokens::as_calling_thread(thread_id, call)
            .await
            .into_response()
    }
}

/// Helper that is turned off (`FONDATION_COMPUTER_HELPER=none`): every call is unavailable.
struct NoHelper;

#[async_trait::async_trait]
impl HelperClient for NoHelper {
    async fn call(&self, _req: HelperRequest) -> Result<HelperResponse, HelperError> {
        Err(HelperError::HelperUnavailable(
            "Fondation Computer Helper is turned off".into(),
        ))
    }
}

/// `FONDATION_COMPUTER_HELPER` value that turns the helper off (the repository's cargo config
/// sets it for `cargo test`, so no test writes the real `computer.token`).
const HELPER_OFF: &str = "none";

#[derive(Debug, PartialEq, Eq)]
enum HelperChoice {
    /// `helper_client_from_env(data_dir)`: the helper socket, or the process client for a path.
    FromEnv,
    Disabled,
}

fn helper_choice(env: Option<&str>) -> HelperChoice {
    match env.map(str::trim) {
        Some(HELPER_OFF) => HelperChoice::Disabled,
        _ => HelperChoice::FromEnv,
    }
}

/// False in this crate's unit tests: the socket client rewrites the real `computer.token`.
fn socket_helper_allowed() -> bool {
    !cfg!(test)
}

fn default_helper(data_dir: &Path) -> Arc<dyn HelperClient> {
    let env = std::env::var("FONDATION_COMPUTER_HELPER").ok();
    match helper_choice(env.as_deref()) {
        HelperChoice::Disabled => Arc::new(NoHelper),
        HelperChoice::FromEnv => {
            let socket = env.as_deref().is_none_or(|v| v.trim().is_empty());
            if socket && !socket_helper_allowed() {
                tracing::warn!("bot_helper_socket_refused_in_tests");
                return Arc::new(NoHelper);
            }
            helper_client_from_env(data_dir)
        }
    }
}

/// `bots.` keys the apps edit through `/api/kv`: the bots settings (never-capture list, stop
/// hotkey, journal retention). They have no `/api/bots` route, and their writes need the API
/// token ([`kv_token_refusal`]): the never-capture list is a privacy control.
pub const CLIENT_BOTS_KV_KEYS: [&str; 3] = [
    fondation_bots::store::KV_NEVER_CAPTURE,
    fondation_bots::store::KV_STOP_HOTKEY,
    fondation_bots::store::KV_JOURNAL_RETENTION_DAYS,
];
/// Refusal of a bots setting change through `/api/kv` without the API token (401).
pub const SETTING_TOKEN_REFUSED: &str = "Changing bots settings needs the Fondation API token (Authorization: Bearer), even on this Mac.";
/// Refusal of a price change without the API token while it is required (401).
pub const PRICE_TOKEN_REFUSED: &str = "Changing model prices needs the Fondation API token (Authorization: Bearer), even on this Mac.";

/// Refusal of a usage-limit reset without the API token while it is required (401).
pub const RESET_TOKEN_REFUSED: &str =
    "Using a usage reset needs the Fondation API token (Authorization: Bearer), even on this Mac.";

/// Refusal of a settings import or undo without the API token while it is required (401).
pub const IMPORT_TOKEN_REFUSED: &str = "Importing or undoing imported settings needs the Fondation API token (Authorization: Bearer), even on this Mac.";
/// Keys only the settings import writes (`settings_import`: its backup, last run and the client
/// preferences it publishes). The undo replays the backup, so no request may plant one (B-I1).
pub const IMPORT_KV_PREFIX: &str = "import.source.";
/// Prefix the settings import used before `import.source.`; guarded the same way until
/// [`crate::settings_import::migrate_legacy_keys`] moves its keys.
pub const LEGACY_IMPORT_KV_PREFIX: &str = "import.t3.";

/// Keys of the device connectors (`device_connectors.rs`): the vault index (its names include
/// the bots' `TELEGRAM_BOT_*` tokens), the `/mcp/device` bearer, devices, grants, log and the
/// password sources. Only the daemon writes them, through the `/api/device-connectors` routes.
pub const DEVICE_CONNECTORS_KV_PREFIX: &str = "device_connectors.";
/// Refusal of an `/api/kv` write or delete of a device connectors key (403).
pub const DEVICE_CONNECTORS_KV_WRITE_REFUSED: &str = "Device connectors data is managed by the Fondation daemon and cannot be written through /api/kv; use the /api/device-connectors routes.";
/// Refusal of an `/api/kv` read of a device connectors key without the API token (401).
pub const DEVICE_CONNECTORS_KV_READ_REFUSED: &str = "Reading device connectors data needs the Fondation API token (Authorization: Bearer), even on this Mac.";

/// `/api/kv` refuses writes and deletes on these keys, with this text (403):
/// - every `bots.` key but the bots settings ([`CLIENT_BOTS_KV_KEYS`]). Only the daemon writes
///   them through its store: `bots.stopped` (clients use the `/api/bots` routes `stop-all`,
///   `resume-all`, `state`) and the cost ledger `bots.cost.<bot>.<day>` (I2: no request resets
///   a day's spend);
/// - every `import.source.` key ([`IMPORT_KV_PREFIX`], and its legacy prefix): only the importer
///   writes them;
/// - every `device_connectors.` key ([`DEVICE_CONNECTORS_KV_PREFIX`]), token or not: dropping
///   a `TELEGRAM_BOT_*` entry from the vault index would hide the token from the channel hub
///   after the next start (T8 rereview I1).
///
/// Keys are matched after the path is decoded (`%2E` is a dot), case included: the KV keys are
/// case sensitive, so `Device_Connectors.vault` is another, unused key.
pub fn kv_write_refused(key: &str) -> Option<String> {
    if key.starts_with(DEVICE_CONNECTORS_KV_PREFIX) {
        return Some(DEVICE_CONNECTORS_KV_WRITE_REFUSED.to_string());
    }
    if key.starts_with(IMPORT_KV_PREFIX) || key.starts_with(LEGACY_IMPORT_KV_PREFIX) {
        return Some(format!(
            "{key} is written by the settings import only and cannot be written through /api/kv."
        ));
    }
    (key.starts_with("bots.") && !CLIENT_BOTS_KV_KEYS.contains(&key)).then(|| {
        format!(
            "{key} is managed by the Fondation daemon and cannot be written through /api/kv; \
             use the /api/bots routes (stop-all, resume-all, state)."
        )
    })
}

/// Keys whose `/api/kv` writes need the API token ([`kv_token_refusal`]): the model prices and
/// the bots settings.
pub fn kv_key_needs_token(key: &str) -> bool {
    kv_key_is_prices(key) || CLIENT_BOTS_KV_KEYS.contains(&key)
}

/// Every key `/api/kv` guards (refused, or token only). The one predicate for any path that
/// writes the KV from data it did not build itself, such as the settings import's undo replaying its
/// backup (B-I1): such a path skips these keys, so the lists cannot drift.
pub fn kv_key_guarded(key: &str) -> bool {
    kv_write_refused(key).is_some() || kv_key_needs_token(key)
}

/// Whether a guarded HTTP write outside `/api/bots` (prices, bots settings through `/api/kv`,
/// settings import and undo) lacks the API token, the Fondation Connect tunnel and the token
/// accepted. Before
/// the bot host is installed the token counts as required (fails closed, B-m1). The command
/// path ([`local_token_refusal`]) keeps the host's flag only: commands the daemon dispatches in
/// process before the install (boot recovery) carry no request auth.
fn guarded_write_token_refused(rt: &FondationRuntime) -> bool {
    let required = rt.bot_host().is_none_or(|h| h.local_token_required());
    let without_token = !local_guard::current_request_auth().is_some_and(|a| a.counts_as_token());
    required && without_token
}

/// Refusal of a settings import that writes (not a dry run) or of its undo, from a local
/// request without the API token, under the rule of [`needs_local_token`]: both write the KV
/// and the provider instances.
pub fn import_write_refused(rt: &FondationRuntime) -> Option<&'static str> {
    let refused = guarded_write_token_refused(rt);
    if refused {
        tracing::warn!("settings_import_without_token_refused");
    }
    refused.then_some(IMPORT_TOKEN_REFUSED)
}

/// Refusal of an `/api/kv` read of channel data without the API token (401).
pub const CHANNEL_KV_READ_REFUSED: &str = "Reading bot channel data needs the Fondation API token (Authorization: Bearer), even on this Mac.";

/// Whether `key` holds bot channel data (P3): a bot's channel settings (allowed Telegram ids
/// and iMessage handles), its counters and recent unknown senders, the Telegram offset, and the
/// iMessage cursor and delivered guids (`bots.<bot>.channels`, `bots.<bot>.channels.stats`,
/// `bots.<bot>.telegram.*`, `bots.imessage.*`).
pub fn kv_key_is_channel_data(key: &str) -> bool {
    key.strip_prefix("bots.").is_some_and(|rest| {
        rest.split('.')
            .any(|seg| matches!(seg, "channels" | "telegram" | "imessage"))
    })
}

/// Refusal of an `/api/kv` read of channel data ([`kv_key_is_channel_data`]) or of a device
/// connectors key ([`DEVICE_CONNECTORS_KV_PREFIX`]) without the API token, under the rule of
/// [`needs_local_token`] (the channel view needs it too): who may drive a bot from Telegram or
/// iMessage, the vault's names and the `/mcp/device` bearer are not for any local process to
/// read. `None` for any other key.
pub fn kv_read_refusal(rt: &FondationRuntime, key: &str) -> Option<&'static str> {
    if key.starts_with(DEVICE_CONNECTORS_KV_PREFIX) {
        let refused = guarded_write_token_refused(rt);
        if refused {
            tracing::warn!("device_connectors_kv_read_without_token_refused");
        }
        return refused.then_some(DEVICE_CONNECTORS_KV_READ_REFUSED);
    }
    if !kv_key_is_channel_data(key) {
        return None;
    }
    let refused = guarded_write_token_refused(rt);
    if refused {
        tracing::warn!("bots_channel_kv_read_without_token_refused");
    }
    refused.then_some(CHANNEL_KV_READ_REFUSED)
}

/// Whether `/api/kv/{key}` holds the model prices (`usage.model_prices`): its writes follow
/// [`price_write_refused`], like `PUT /api/usage/prices`.
pub fn kv_key_is_prices(key: &str) -> bool {
    key == fondation_usage::scan::MODEL_PRICES_KEY
}

/// Refusal of an `/api/kv` write or delete under the token rule of [`needs_local_token`]: the
/// model prices ([`price_write_refused`]) and the bots settings of [`CLIENT_BOTS_KV_KEYS`]
/// (a tokenless local process must not clear the never-capture list). `None` for any other key.
pub fn kv_token_refusal(rt: &FondationRuntime, key: &str) -> Option<&'static str> {
    if kv_key_is_prices(key) {
        return price_write_refused(rt);
    }
    if !kv_key_needs_token(key) {
        return None;
    }
    let refused = guarded_write_token_refused(rt);
    if refused {
        tracing::warn!("bots_setting_write_without_token_refused");
    }
    refused.then_some(SETTING_TOKEN_REFUSED)
}

/// Refusal of a write that changes model prices (I2: `PUT /api/usage/prices` and
/// `/api/kv/usage.model_prices`) from a local request without the API token, under the rule of
/// [`needs_local_token`], the Fondation Connect tunnel accepted. Prices set what a native bot's turn costs against its daily cap.
pub fn price_write_refused(rt: &FondationRuntime) -> Option<&'static str> {
    let refused = guarded_write_token_refused(rt);
    if refused {
        tracing::warn!("price_write_without_token_refused");
    }
    refused.then_some(PRICE_TOKEN_REFUSED)
}

/// Refusal of a usage-limit reset (`usage_limit_reset`) from a local request without the API
/// token, under the rule of [`needs_local_token`]: it spends a credit and cannot be undone.
pub fn reset_redeem_refused(rt: &FondationRuntime) -> Option<&'static str> {
    let refused = guarded_write_token_refused(rt);
    if refused {
        tracing::warn!("usage_reset_without_token_refused");
    }
    refused.then_some(RESET_TOKEN_REFUSED)
}

/// Helper relaunches asked by the daemon's supervisor (tests only).
#[cfg(test)]
static RELAUNCH_CALLS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// `SupervisorConfig::relaunch_helper` of the daemon: opens the helper app from the first
/// helper failure on, at most once every 10 s, never when `FONDATION_COMPUTER_HELPER` is set.
fn relaunch_helper() {
    #[cfg(test)]
    RELAUNCH_CALLS.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    fondation_bots::helper_launcher::relaunch_default();
}

/// Supervisor settings of the daemon. Nothing else starts the helper on a fresh install
/// (it registers its login item at its first launch), so the relaunch is wired here.
fn supervisor_config() -> SupervisorConfig {
    SupervisorConfig {
        relaunch_helper: Arc::new(relaunch_helper),
        keep_awake: Arc::new(|| {
            Some(Box::new(crate::turn_effects::KeepAwake::start(true)) as Box<dyn Send>)
        }),
        ..SupervisorConfig::default()
    }
}

/// Builds the bots runtime once, starts its supervisor and returns the bot routes.
/// `helper` replaces the default client (`FONDATION_COMPUTER_HELPER` or the helper socket).
pub fn install(rt: &Arc<FondationRuntime>, helper: Option<Arc<dyn HelperClient>>) -> Router {
    install_with(rt, helper, None)
}

/// `install` with the bot folders under `bots_root` instead of `~/.fondation/bots` (tests).
/// Only the first call builds the runtime; later calls serve it (`build_router` after a test's
/// own install reuses the injected helper).
pub fn install_with(
    rt: &Arc<FondationRuntime>,
    helper: Option<Arc<dyn HelperClient>>,
    bots_root: Option<PathBuf>,
) -> Router {
    install_full(rt, helper, bots_root, None)
}

/// `install_with` whose native bots build their model clients with `native_clients` instead
/// of [`default_client_factory`]. Test only (a fake vendor, without any environment variable):
/// the daemon calls `install`.
#[doc(hidden)]
pub fn install_full(
    rt: &Arc<FondationRuntime>,
    helper: Option<Arc<dyn HelperClient>>,
    bots_root: Option<PathBuf>,
    native_clients: Option<ClientFactory>,
) -> Router {
    if let Some(bots) = rt.bots() {
        return guarded_router(rt, (*bots).clone());
    }
    let helper = helper.unwrap_or_else(|| default_helper(rt.store.data_dir()));
    let paths = BotPaths::new(bots_root.unwrap_or_else(BotPaths::default_root));
    let store = Arc::new(BotStore::new(Arc::clone(&rt.store)));
    let approvals = Arc::new(Approvals::new());
    let host = Arc::new(RuntimeBotHost::new(rt));
    let mut engines: HashMap<&'static str, Arc<dyn TurnEngine>> = HashMap::new();
    engines.insert(
        "provider",
        Arc::new(ProviderEngine::new(host.clone(), paths.clone()).with_store(Arc::clone(&store))),
    );
    // Native turns: run as runs of the home thread on the hidden adapter; computer calls go
    // through the same gate chain as `fondation-computer`, wired once the runtime exists.
    let gate = Arc::new(SupervisorToolGate::new());
    let adapter = crate::bots_native::install(rt);
    let native = Arc::new(NativeEngine::new(NativeEngineDeps {
        secrets: Arc::new(crate::bots_native::VaultSecretSource),
        host: Arc::new(crate::bots_native::RemoteNativeRunHost::new(rt, adapter)),
        gate: gate.clone(),
        store: Arc::clone(&rt.store),
        bots_root: paths.root().to_path_buf(),
        // Unset `HOME`: an empty path, so every native turn fails (`home_unavailable`)
        // and says so in its home thread; never another folder in its place.
        home: native_home(std::env::var_os("HOME")).unwrap_or_else(|| {
            tracing::error!("bot_native_home_unset");
            PathBuf::new()
        }),
        clients: native_clients.unwrap_or_else(default_client_factory),
    }));
    // The cost route and the usage limit cards read the engine's own ledger.
    let ledger = Arc::clone(native.ledger());
    engines.insert("native", native);
    let supervisor = BotSupervisor::new(
        Arc::clone(&store),
        Arc::clone(&helper),
        host.clone(),
        Arc::clone(&approvals),
        paths.clone(),
        engines.clone(),
        supervisor_config(),
    );
    // The channels (P3) push into the inbox through the store and wake the supervisor; the
    // supervisor hands each finished turn back to them (the reply goes out on the channel the
    // entry came from). The hook is set before the supervisor starts, so a turn resumed at
    // boot still gets its reply.
    let channels = crate::bot_channels::channel_hub(
        Arc::clone(&rt.store),
        Arc::new(RuntimeInboxSink::from_parts(
            Arc::clone(&store),
            &supervisor,
        )),
        Arc::clone(&helper),
    );
    // Heartbeat and briefing entries end in the proactive hook (SPEC 13.2); every other entry
    // goes on to the channels.
    supervisor.set_reply_hook(fondation_bots::proactive::hook(
        Arc::clone(&store),
        paths.clone(),
        channels.clone(),
    ));
    // Bot team (P4): the room thread and the notices go through the daemon's team host. The
    // supervisor hands each finished turn to the team (room report) and the global stop.
    let team = Arc::new(fondation_bots::team::TeamService::new(
        Arc::clone(&rt.store),
        Arc::clone(&store),
        Arc::new(crate::bots_team_host::RuntimeTeamHost::new(rt)),
    ));
    supervisor.set_team(Arc::clone(&team));
    let bots = BotsRuntime {
        store,
        helper,
        supervisor,
        engines,
        host: host.clone(),
        paths,
        mcp_tokens: Arc::new(McpTokens::new()),
        approvals,
        screens: Arc::new(ScreenSlots::new()),
        ledger,
        channels,
        team,
    };
    gate.install(bots.clone());
    if rt.slots.set(Arc::new(bots.clone())).is_err() {
        // Another caller won the race: serve its runtime.
        return rt
            .bots()
            .map_or_else(Router::new, |b| guarded_router(rt, (*b).clone()));
    }
    let _ = rt.slots.set(host);
    // Home threads settled before the orchestrator refused it come back to the list.
    crate::thread_bulk::unsettle_bot_home_threads(rt);
    cleanup_orphans(rt, &bots.store);
    if tokio::runtime::Handle::try_current().is_ok() {
        bots.supervisor.start();
        crate::bots_journal_sweep::spawn(bots.clone(), rt.shutdown.clone());
        start_channels(&bots);
        fondation_bots::proactive::start(&bots);
    } else {
        tracing::warn!("bot_supervisor_not_started");
    }
    guarded_router(rt, bots)
}

/// Starts the channels turned on in every bot's settings (Telegram polls, the iMessage poll).
/// The bots are read again after a failure ([`list_with_retry`]).
fn start_channels(bots: &BotsRuntime) {
    let (store, hub) = (bots.store.clone(), bots.channels.clone());
    tokio::spawn(async move {
        let list = || {
            store
                .list_bots()
                .map(|list| list.into_iter().map(|b| b.id).collect())
        };
        match list_with_retry(list, CHANNEL_LIST_FIRST_DELAY).await {
            Some(ids) => hub.start_all(&ids).await,
            None => tracing::warn!(tries = CHANNEL_LIST_TRIES, "bots_channels_start_skipped"),
        }
    });
}

/// Tries at reading the bots before the channels give up until the next start.
const CHANNEL_LIST_TRIES: u32 = 5;
/// Wait after the first failed read, doubled after each failure up to [`CHANNEL_LIST_MAX_DELAY`].
const CHANNEL_LIST_FIRST_DELAY: std::time::Duration = std::time::Duration::from_secs(1);
const CHANNEL_LIST_MAX_DELAY: std::time::Duration = std::time::Duration::from_secs(30);

/// `list()` until it succeeds, at most [`CHANNEL_LIST_TRIES`] times, waiting `first_delay`
/// after the first failure and twice as long after each next one (at most
/// [`CHANNEL_LIST_MAX_DELAY`]). Each failure logs a fixed line: never the error text.
async fn list_with_retry<E>(
    mut list: impl FnMut() -> Result<Vec<String>, E>,
    first_delay: std::time::Duration,
) -> Option<Vec<String>> {
    let mut delay = first_delay;
    for attempt in 1..=CHANNEL_LIST_TRIES {
        match list() {
            Ok(ids) => return Some(ids),
            Err(_) => tracing::warn!(attempt, "bots_channels_list_failed"),
        }
        if attempt < CHANNEL_LIST_TRIES {
            tokio::time::sleep(delay).await;
            delay = (delay * 2).min(CHANNEL_LIST_MAX_DELAY);
        }
    }
    None
}

/// The native engine's home folder: `HOME` when it is an absolute path, else `None`.
fn native_home(home: Option<std::ffi::OsString>) -> Option<PathBuf> {
    home.map(PathBuf::from).filter(|p| p.is_absolute())
}

/// Startup cleanup (M14): a `bot:` home thread whose bot row does not exist (crash between the
/// thread and the row, archive that failed at deletion) is archived with its project, and a
/// `prj_bot_` project with no thread at all (`CreateThread` failed after `CreateProject`) is
/// deleted. Runs before the supervisor and the routes serve anything.
fn cleanup_orphans(rt: &Arc<FondationRuntime>, store: &BotStore) {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return;
    };
    let bots = match store.list_bots() {
        Ok(b) => b,
        Err(e) => {
            tracing::warn!(error = %e, "bot_orphan_cleanup_skipped");
            return;
        }
    };
    let known: HashSet<&str> = bots.iter().map(|b| b.id.as_str()).collect();
    let mut orphans: Vec<&str> = state
        .threads
        .values()
        .filter(|t| t.archived_at_ms.is_none() && is_bot_home_thread(t))
        .filter(|t| {
            let id = t
                .link_origin
                .as_deref()
                .and_then(|o| o.strip_prefix("bot:"));
            id.is_some_and(|id| !known.contains(id))
        })
        .map(|t| t.id.as_str())
        .collect();
    orphans.sort_unstable();
    for thread_id in orphans {
        match rt.dispatch(CommandEnvelope {
            idempotency_key: new_key("bot_orphan_archive", thread_id),
            command: OrchestrationCommand::ArchiveBotHomeThread {
                thread_id: thread_id.to_string(),
            },
        }) {
            Ok(_) => tracing::info!(thread_id, "bot_orphan_thread_archived"),
            Err(e) => tracing::warn!(thread_id, error = %e, "bot_orphan_archive_failed"),
        }
    }
    let mut empty: Vec<&str> = state
        .projects
        .keys()
        .filter(|p| is_bot_project(p))
        .filter(|p| !state.threads.values().any(|t| &t.project_id == *p))
        .map(String::as_str)
        .collect();
    empty.sort_unstable();
    for project_id in empty {
        match rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: new_key("bot_orphan_project", project_id),
            command: OrchestrationCommand::DeleteProject {
                project_id: project_id.to_string(),
            },
        }) {
            Ok(_) => tracing::info!(project_id, "bot_orphan_project_deleted"),
            Err(e) => tracing::warn!(project_id, error = %e, "bot_orphan_project_delete_failed"),
        }
    }
}

/// `bots_router`, the team routes (`team_router`) and the native key routes
/// (`bots_native::router`) behind `bots_gate`.
fn guarded_router(rt: &Arc<FondationRuntime>, bots: BotsRuntime) -> Router {
    let gate = Arc::new(GateState {
        guard: local_guard::Guard::for_data_dir(rt.store.data_dir()),
        host: rt.bot_host(),
        has_operate: || crate::connection_scopes::has(AuthScope::OrchestrationOperate),
    });
    let bot_mcp_routes = Router::new()
        .route(
            &format!("{BOT_MCP_PREFIX}{{thread_id}}"),
            axum::routing::post(bot_mcp),
        )
        .with_state(Arc::clone(rt));
    let team = fondation_bots::team::team_router(Arc::clone(&bots.team));
    bots_router(bots)
        .merge(team)
        .merge(crate::bots_native::router().with_state(Arc::clone(rt)))
        .route_layer(axum::middleware::from_fn_with_state(gate, bots_gate))
        .merge(bot_mcp_routes)
}

struct GateState {
    guard: local_guard::Guard,
    host: Option<Arc<RuntimeBotHost>>,
    /// The connection's grant (`connection_scopes`), a function so tests can pick it.
    has_operate: fn() -> bool,
}

/// `/api/bots` routes that widen what a bot may do (Ruling I11): create a bot, change one
/// (mode, policy, limits, engine), resume one or all, write its inbox or its `MEMORY.md`, set
/// or remove a native vendor's API key, every channel route, reads included (P3), and the
/// team writes: who a bot may message and the team room (P4).
pub fn needs_local_token(method: &Method, path: &str) -> bool {
    let seg: Vec<&str> = path.trim_end_matches('/').split('/').collect();
    match seg.as_slice() {
        ["", "api", "bots"] => method == Method::POST,
        // VM workspaces (P4): every write (create, update, install, start, stop, show,
        // delete). A bot's shell runs on the host without the token: it must not drive VMs.
        ["", "api", "bots", "vms", ..] => method != Method::GET,
        ["", "api", "bots", "resume-all"] => method == Method::POST,
        // Team (P4): the room settings and who a bot may message. Before the `{id}` arm.
        ["", "api", "bots", "room"] | ["", "api", "bots", _, "team"] => method == Method::PUT,
        // DELETE also deletes the bot's Telegram token from the vault.
        ["", "api", "bots", _] => method == Method::PATCH || method == Method::DELETE,
        ["", "api", "bots", _, "inbox" | "resume"] => method == Method::POST,
        ["", "api", "bots", _, "memory"] => method == Method::PUT,
        // Proactive (SPEC 13.6): the settings, USER.md and an accepted memory suggestion.
        ["", "api", "bots", _, "proactive"] | ["", "api", "bots", _, "memory", "user"] => {
            method == Method::PUT
        }
        ["", "api", "bots", _, "memory", "suggestions", _, "accept"] => method == Method::POST,
        ["", "api", "bots", "native", "keys", _] => {
            method == Method::PUT || method == Method::DELETE
        }
        // Channels (P3): every method. The view lists the allowed senders, the writes store a
        // Telegram token or change who may drive the bot, the test sends a message.
        ["", "api", "bots", _, "channels", ..] => true,
        _ => false,
    }
}

/// Refusal for a bot action that needs the API token:
/// a local request without it, and a command with no request auth at all (it did not come
/// through the guard, C-2). The daemon's own bot work goes through `dispatch_bot_runtime`.
fn local_token_refusal(host: Option<&RuntimeBotHost>) -> Option<String> {
    let required = host.is_some_and(RuntimeBotHost::local_token_required);
    let refused = !local_guard::current_request_auth().is_some_and(|a| a.counts_as_token());
    (required && refused).then(|| LOCAL_TOKEN_REFUSED.to_string())
}

/// Route layer of the bot routes (I9, I11): any write under `/api/bots` needs
/// `orchestration:operate` (403), and the routes of [`needs_local_token`] (writes, and the
/// channel view) need the API token even on loopback once it is required (401). `POST /mcp/computer/{thread}` has its own
/// per-thread token and is not touched.
async fn bots_gate(State(gate): State<Arc<GateState>>, req: Request, next: Next) -> Response {
    let path = req.uri().path();
    let write = !matches!(*req.method(), Method::GET | Method::HEAD | Method::OPTIONS);
    if path == "/api/bots" || path.starts_with("/api/bots/") {
        if write && !(gate.has_operate)() {
            return refusal(
                StatusCode::FORBIDDEN,
                codes::OPERATE_REQUIRED,
                OPERATE_REFUSED,
            );
        }
        if needs_local_token(req.method(), path) {
            let auth = local_guard::RequestFacts {
                method: req.method(),
                path,
                headers: req.headers(),
                peer: None,
                tunnel: req.extensions().get::<local_guard::TunnelPeer>().is_some(),
            };
            let required = gate
                .host
                .as_deref()
                .is_none_or(RuntimeBotHost::local_token_required);
            if required && !gate.guard.auth_of(&auth).counts_as_token() {
                tracing::warn!(method = %req.method(), "bot_request_without_token_refused");
                return refusal(
                    StatusCode::UNAUTHORIZED,
                    codes::LOCAL_TOKEN_REQUIRED,
                    LOCAL_TOKEN_REFUSED,
                );
            }
        }
    }
    next.run(req).await
}

use crate::bots_native::coded_error as refusal;

/// A client command that widens what a bot may do (Ruling I11): the answer to a bot card, a
/// message to a bot (`SendTurn`/`QueueTurn`/`SteerRun` on its home thread), and a runtime mode
/// set on a thread of a bot project (home thread, subagent, side chat) or a thread created in
/// one.
pub(crate) fn command_needs_local_token(
    state: &OrchestratorState,
    cmd: &OrchestrationCommand,
) -> bool {
    let thread = |id: &str| state.threads.get(id);
    let in_bot_project = |id: &str| thread(id).is_some_and(|t| is_bot_project(&t.project_id));
    let message = |id: &str, mode: &Option<_>| {
        thread(id).is_some_and(is_bot_home_thread) || (mode.is_some() && in_bot_project(id))
    };
    match cmd {
        OrchestrationCommand::RespondApproval { request_id, .. } => {
            request_id.starts_with(fondation_bots::BOT_REQUEST_PREFIX)
        }
        OrchestrationCommand::SendTurn {
            thread_id,
            runtime_mode,
            ..
        } => message(thread_id, runtime_mode),
        OrchestrationCommand::QueueTurn {
            thread_id, choices, ..
        }
        | OrchestrationCommand::SteerRun {
            thread_id, choices, ..
        } => message(thread_id, &choices.runtime_mode),
        OrchestrationCommand::UpdateThread {
            thread_id,
            runtime_mode: Some(_),
            ..
        } => in_bot_project(thread_id),
        OrchestrationCommand::CreateThread { project_id, .. } => is_bot_project(project_id),
        _ => false,
    }
}

/// Status of a dispatch error for `/api/dispatch`: the bot rules' policy refusals answer 409
/// (M16, like the shell move and the handoff), a bot action without the API token 401, any
/// other error 400.
pub fn dispatch_error_status(error: &str) -> StatusCode {
    use fondation_orchestrator::OrchestratorError as E;
    let policy = [
        E::BotHomeThreadMove,
        E::MoveIntoBotProject,
        E::BotProjectReserved,
    ]
    .map(|e| e.to_string());
    if policy.iter().any(|m| m == error) {
        StatusCode::CONFLICT
    } else if error == LOCAL_TOKEN_REFUSED {
        StatusCode::UNAUTHORIZED
    } else {
        StatusCode::BAD_REQUEST
    }
}

/// `fondation-computer` and the turn's system notes, for a bot home thread only.
pub fn session_for(rt: &FondationRuntime, thread_id: &str) -> SessionMcp {
    session_for_turn(rt, thread_id).session
}

/// What a turn of a thread gets from the bots side.
#[derive(Debug, Default)]
pub struct BotTurnSession {
    /// `fondation-computer` and the turn's notes (empty outside bot home threads).
    pub session: SessionMcp,
    /// The turn runs a webhook-origin entry: it gets `session` alone, without the daemon's
    /// other servers (browser, devices, connectors, memory, widgets) and without the primary
    /// Fondation MCP server, so webhook data cannot reach them (Ruling I10, C-3).
    pub webhook: bool,
    /// The thread is a bot home thread.
    pub bot_home: bool,
}

impl BotTurnSession {
    /// The primary Fondation MCP server of the turn: none for a webhook turn, the bot's own
    /// path for a bot turn (what it launches or schedules there is tagged with its bot, C-1),
    /// the plain `/mcp` otherwise.
    pub fn primary_mcp_url(&self, http_port: u16, thread_id: &str) -> Option<String> {
        if self.webhook {
            None
        } else if self.bot_home {
            Some(format!(
                "http://127.0.0.1:{http_port}{BOT_MCP_PREFIX}{thread_id}"
            ))
        } else {
            Some(format!("http://127.0.0.1:{http_port}/mcp"))
        }
    }
}

/// `session_for`, whether the turn comes from a webhook, and whether the thread is a bot's.
pub fn session_for_turn(rt: &FondationRuntime, thread_id: &str) -> BotTurnSession {
    let Some(bots) = rt.bots() else {
        return BotTurnSession::default();
    };
    match bots.store.bot_by_home_thread(thread_id) {
        Ok(Some(_)) => {}
        Ok(None) => return BotTurnSession::default(),
        Err(e) => {
            tracing::warn!(error = %e, "bot_home_thread_lookup_failed");
            return BotTurnSession::default();
        }
    }
    let host = rt.bot_host();
    let notes = host
        .as_ref()
        .map(|h| h.take_notes(thread_id))
        .unwrap_or_default();
    let webhook = host.is_some_and(|h| h.webhook_turns.lock().remove(thread_id));
    let session = SessionMcp {
        servers: vec![SessionMcpServer {
            name: mcp::SERVER_NAME.into(),
            url: mcp::endpoint(rt.http_port, thread_id),
            headers: vec![(
                "Authorization".into(),
                format!("Bearer {}", bots.mcp_tokens.token_for(thread_id)),
            )],
            stdio: None,
        }],
        notes,
    };
    BotTurnSession {
        session,
        webhook,
        bot_home: true,
    }
}

/// A message the user sends to a bot home thread (`SendTurn` or `QueueTurn`) goes to the bot
/// inbox instead of starting a turn; the supervisor runs it with the same run id. The bots
/// runtime's own commands (`bot_runtime`: the engine's turns) and every other command pass
/// through (`None`), except a command that widens a bot from a local request without the API
/// token while it is required (`command_needs_local_token`, refused).
pub fn intercept(
    rt: &Arc<FondationRuntime>,
    env: &CommandEnvelope,
    bot_runtime: bool,
) -> Option<Result<CommandReceipt, String>> {
    if bot_runtime {
        return None;
    }
    let host = rt.bot_host();
    if let Some(refused) = local_token_refusal(host.as_deref())
        && let Ok(state) = rt.store.load_orchestrator_state()
        && command_needs_local_token(&state, &env.command)
    {
        tracing::warn!("bot_command_without_token_refused");
        return Some(Err(refused));
    }
    let (thread_id, run_id, text) = match &env.command {
        OrchestrationCommand::SendTurn {
            thread_id,
            run_id,
            text,
            ..
        }
        | OrchestrationCommand::QueueTurn {
            thread_id,
            run_id,
            text,
            ..
        } => (thread_id, run_id, text),
        _ => return None,
    };
    let bots = rt.bots()?;
    let bot = match bots.store.bot_by_home_thread(thread_id) {
        Ok(Some(b)) => b,
        Ok(None) => return None,
        Err(e) => {
            // Not a confirmed home thread: the message takes the ordinary path.
            tracing::warn!(error = %e, "bot_home_thread_lookup_failed");
            return None;
        }
    };
    let pushed = bots.store.push_inbox(
        NewInboxEntry {
            bot_id: bot.id.clone(),
            source: InboxSource::App,
            source_ref: Some(run_id.clone()),
            coalesce_key: None,
            body: text.clone(),
            origin: InboxOrigin::Local,
        },
        now_ms(),
    );
    match pushed {
        Ok(PushOutcome::Duplicate(_)) => {}
        Ok(PushOutcome::Created(_) | PushOutcome::Coalesced(_)) => {
            if tokio::runtime::Handle::try_current().is_ok() {
                bots.supervisor.notify(&bot.id);
            }
        }
        Err(e) => return Some(Err(e.to_string())),
    }
    Some(Ok(CommandReceipt {
        idempotency_key: env.idempotency_key.clone(),
        committed_seq: 0,
        thread_id: Some(thread_id.clone()),
    }))
}

/// `push_scheduled` before `install` built the bots runtime (daemon start): a run that is due
/// keeps its slot and is retried on the next tick.
pub const BOTS_NOT_READY: &str = "Bots are not ready yet";
/// Prefix of the error for a bot id that does not exist (the bots runtime is installed).
const BOT_NOT_FOUND: &str = "Bot not found: ";

/// True for the error of a run aimed at a bot that does not exist: retrying cannot help.
pub fn is_missing_bot(error: &str) -> bool {
    error.starts_with(BOT_NOT_FOUND)
}

/// A scheduled task run aimed at a bot (SPEC section 6): a `schedule` entry in its inbox, with
/// the task id as `source_ref`, merged with a pending run of the same key. `origin` is
/// `Webhook` for a webhook delivery (a merge makes the pending entry a webhook one). Returns the
/// bot's home thread, and true when the run merged into a pending entry. Fails with
/// `Bot not found: <id>` for an unknown bot, `BOTS_NOT_READY` before the bots runtime exists.
pub fn push_scheduled(
    rt: &Arc<FondationRuntime>,
    bot_id: &str,
    task: &fondation_protocol::ScheduledTask,
    body: String,
    coalesce_key: String,
    origin: InboxOrigin,
) -> Result<(String, bool), String> {
    let bots = rt.bots().ok_or_else(|| BOTS_NOT_READY.to_string())?;
    let bot = bots
        .store
        .get_bot(bot_id)
        .map_err(|e| e.to_string())?
        .ok_or_else(|| format!("{BOT_NOT_FOUND}{bot_id}"))?;
    let pushed = bots
        .store
        .push_inbox(
            NewInboxEntry {
                bot_id: bot.id.clone(),
                source: InboxSource::Schedule,
                source_ref: Some(task.id.clone()),
                coalesce_key: Some(coalesce_key),
                body,
                origin,
            },
            now_ms(),
        )
        .map_err(|e| e.to_string())?;
    if tokio::runtime::Handle::try_current().is_ok() {
        bots.supervisor.notify(&bot.id);
    }
    let coalesced = matches!(pushed, PushOutcome::Coalesced(_));
    let webhook = origin == InboxOrigin::Webhook;
    tracing::info!(
        bot_id = %bot.id,
        task_id = %task.id,
        coalesced,
        webhook,
        "bot_schedule_queued"
    );
    Ok((bot.home_thread_id, coalesced))
}

/// Delivers the user's answer, given on `thread_id`, to a bot card. False when no bot tool
/// call waits for it, or when the card belongs to another thread (M10: a card is answered
/// only in its bot's home thread).
pub fn resolve_card(
    rt: &FondationRuntime,
    thread_id: &str,
    request_id: &str,
    approved: bool,
    text: Option<&str>,
) -> bool {
    rt.bots()
        .is_some_and(|b| b.approvals.resolve(thread_id, request_id, approved, text))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    use axum::body::Body;
    use axum::extract::ConnectInfo;
    use axum::http::{Request, StatusCode};
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_bots::computer::{HelperClient, HelperError, HelperRequest, HelperResponse};
    use fondation_bots::{
        Bot, BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotStore, BotWorkspace,
        CardAnswer, HomeTurn, InboxSource,
    };
    use fondation_protocol::{
        ApprovalDecision, CommandEnvelope, InteractionMode, ModelDescriptor, OrchestrationCommand,
        ProviderCapabilities, RuntimeMode,
    };
    use fondation_providers::{
        ProviderAdapter, ProviderError, ProviderEvent, ProviderRegistry, TurnRequest,
    };
    use fondation_store::FondationStore;
    use parking_lot::Mutex;
    use std::net::SocketAddr;
    use std::sync::Arc;
    use tokio::sync::mpsc;
    use tower::ServiceExt;

    #[test]
    fn kv_refuses_every_daemon_owned_bots_key() {
        for key in fondation_bots::store::SUPERVISOR_KV_KEYS {
            let msg = kv_write_refused(key).expect(key);
            assert!(msg.starts_with(key) && msg.contains("/api/bots"), "{msg}");
        }
        for key in [
            "bots.stopped",
            "bots.cost.bot_a.2026-12-16",
            "bots.cost.",
            "bots.anything",
        ] {
            assert!(kv_write_refused(key).is_some(), "{key}");
        }
        // The bots settings the apps edit stay writable, like every key outside `bots.`.
        for key in [
            "bots.never_capture",
            "bots.stop_hotkey",
            "bots.journal_retention_days",
            "usage.model_prices",
            "settings.theme",
            "schedule.t1.options",
            "botsx",
        ] {
            assert_eq!(kv_write_refused(key), None, "{key}");
        }
        assert!(kv_key_is_prices("usage.model_prices"));
        assert!(!kv_key_is_prices("usage.model_prices.x"));
    }

    /// The daemon's supervisor relaunches the helper app on a helper failure, not the default
    /// no-op. `relaunch_default` itself does nothing here: the cargo config sets
    /// `FONDATION_COMPUTER_HELPER=none`, so the real `open` never runs in tests.
    #[test]
    fn daemon_supervisor_relaunches_the_helper() {
        let env = std::env::var("FONDATION_COMPUTER_HELPER").ok();
        assert!(
            fondation_bots::helper_launcher::relaunch_disabled(env.as_deref()),
            "tests must keep the real helper off"
        );
        let before = RELAUNCH_CALLS.load(std::sync::atomic::Ordering::SeqCst);
        (supervisor_config().relaunch_helper)();
        assert!(RELAUNCH_CALLS.load(std::sync::atomic::Ordering::SeqCst) > before);
    }

    const PROVIDER: &str = "fake-prov";
    const BOT: &str = "bot_a";

    struct OkHelper;

    #[async_trait::async_trait]
    impl HelperClient for OkHelper {
        async fn call(&self, req: HelperRequest) -> Result<HelperResponse, HelperError> {
            Ok(HelperResponse {
                id: req.id,
                ok: true,
                result: Some(serde_json::json!({})),
                screenshot_jpeg_b64: None,
                thumb_jpeg_b64: None,
                duration_ms: Some(1),
                error: None,
            })
        }
    }

    /// Thread id, run id, Claude MCP flags and notes of one turn the provider was asked to run.
    type RecordedTurn = (String, String, Vec<String>, Vec<String>);

    /// Records the turns it is asked to run (MCP flags, notes) and the requests it resolves.
    #[derive(Default)]
    struct Recorder {
        turns: Mutex<Vec<RecordedTurn>>,
        resolved: Mutex<Vec<String>>,
        /// Runtime mode of every provider turn, in order.
        modes: Mutex<Vec<RuntimeMode>>,
        /// Working folder of every provider turn, in order.
        cwds: Mutex<Vec<std::path::PathBuf>>,
        /// Primary Fondation MCP server of every provider turn, in order.
        endpoints: Mutex<Vec<Option<String>>>,
        /// When set, a turn stays open (as a real agent waiting on a card) instead of
        /// returning at once, which the runtime would end as `provider_exited`.
        hold: std::sync::atomic::AtomicBool,
    }

    #[async_trait::async_trait]
    impl ProviderAdapter for Recorder {
        fn instance_id(&self) -> &str {
            PROVIDER
        }
        fn label(&self) -> &str {
            "Fake"
        }
        fn driver_kind(&self) -> &str {
            "fake"
        }
        fn default_model(&self) -> Option<String> {
            None
        }
        fn models(&self) -> Vec<ModelDescriptor> {
            vec![]
        }
        fn capabilities(&self) -> ProviderCapabilities {
            ProviderCapabilities::default()
        }
        async fn health_check(&self) -> (bool, Option<String>) {
            (true, None)
        }
        async fn run_turn(
            &self,
            req: TurnRequest,
            _events_tx: mpsc::Sender<ProviderEvent>,
        ) -> Result<(), ProviderError> {
            self.modes.lock().push(req.runtime_mode);
            self.cwds.lock().push(req.cwd.clone());
            self.endpoints.lock().push(req.mcp_endpoint_url.clone());
            self.turns.lock().push((
                req.thread_id.clone(),
                req.run_id.clone(),
                fondation_providers::session_mcp::claude_args(&req.session_mcp),
                req.session_mcp.notes.clone(),
            ));
            if self.hold.load(std::sync::atomic::Ordering::SeqCst) {
                std::future::pending::<()>().await;
            }
            Ok(())
        }
        async fn cancel_turn(&self, _thread_id: &str) -> Result<(), ProviderError> {
            Ok(())
        }
        async fn resolve_request(
            &self,
            _thread_id: &str,
            request_id: &str,
            _approved: bool,
            _text: Option<String>,
        ) -> Result<(), ProviderError> {
            self.resolved.lock().push(request_id.to_string());
            Ok(())
        }
    }

    struct Rig {
        _dir: tempfile::TempDir,
        rt: Arc<FondationRuntime>,
        adapter: Arc<Recorder>,
        home: String,
    }

    fn bot(home: &str) -> Bot {
        Bot {
            id: BOT.into(),
            name: "Scout".into(),
            avatar: "S".into(),
            persona: "p".into(),
            engine: BotEngine::Provider {
                provider_instance_id: PROVIDER.into(),
                model: "m1".into(),
            },
            mode: BotMode::Supervised,
            workspace: BotWorkspace::Session,
            policy: BotPolicy::default(),
            limits: BotLimits::default(),
            home_thread_id: home.into(),
            status: BotStatus::Idle,
            status_reason: None,
            created_at: 1,
            updated_at: 1,
        }
    }

    /// `code` of a bots refusal body.
    async fn code_of(resp: Response) -> String {
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["code"]
            .as_str()
            .unwrap_or_default()
            .to_string()
    }

    /// Runtime with the recording provider, bots over `OkHelper`, one bot whose home thread is made
    /// by `RuntimeBotHost`. `stopped` keeps the supervisor from taking inbox entries.
    async fn rig(stopped: bool) -> Rig {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        let adapter = Arc::new(Recorder::default());
        reg.register(adapter.clone());
        let rt = FondationRuntime::new(id, store, assets, reg, 4321);
        if stopped {
            BotStore::new(Arc::clone(&rt.store))
                .set_stopped(true, 1)
                .unwrap();
        }
        let _router = install_with(&rt, Some(Arc::new(OkHelper)), Some(dir.path().join("bots")));
        // These tests dispatch in process, outside any request: the token tests turn it on.
        rt.bot_host().unwrap().set_local_token_required(false);
        let bots = rt.bots().expect("installed");
        let work = dir.path().join("work"); // Created on disk, as BotPaths::ensure does (REL1).
        std::fs::create_dir_all(&work).unwrap();
        let home = bots
            .host
            .create_home_thread(&bot("pending"), &work)
            .expect("home thread");
        bots.store.create_bot(&bot(&home)).unwrap();
        Rig {
            _dir: dir,
            rt,
            adapter,
            home,
        }
    }

    fn send_turn(thread_id: &str, key: &str, run_id: &str, text: &str) -> CommandEnvelope {
        CommandEnvelope {
            idempotency_key: key.into(),
            command: OrchestrationCommand::SendTurn {
                thread_id: thread_id.into(),
                run_id: run_id.into(),
                text: text.into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
                model_options: None,
                sender: None,
            },
        }
    }

    /// Starts a home turn and opens bot card `request_id` in it, as the bot engine does: the
    /// pending answer is registered first, then the card is shown through `open_card`.
    async fn open_bot_card(
        r: &Rig,
        run_id: &str,
        request_id: &str,
    ) -> fondation_bots::approvals::PendingCard {
        r.adapter
            .hold
            .store(true, std::sync::atomic::Ordering::SeqCst);
        let bots = r.rt.bots().unwrap();
        bots.host
            .start_home_turn(HomeTurn {
                thread_id: r.home.clone(),
                run_id: run_id.into(),
                text: "go".into(),
                sender: None,
                system_notes: vec![],
                mode: BotMode::Supervised,
            })
            .unwrap();
        wait_for("running turn", || {
            bots.host.current_run_id(&r.home).as_deref() == Some(run_id)
        })
        .await;
        let pending = bots.approvals.register(BOT, &r.home, request_id);
        bots.host
            .open_card(&fondation_bots::CardRequest {
                bot_id: BOT.into(),
                bot_name: "Scout".into(),
                thread_id: r.home.clone(),
                request_id: request_id.into(),
                title: "Click Save".into(),
                detail: "click in TextEdit".into(),
                preview_path: None,
                preview_target: None,
            })
            .unwrap();
        pending
    }

    fn plain_thread(rt: &Arc<FondationRuntime>, dir: &std::path::Path) -> String {
        rt.dispatch(CommandEnvelope {
            idempotency_key: "plain_p".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj_plain".into(),
                name: "Plain".into(),
                root_path: dir.display().to_string(),
            },
        })
        .unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: "plain_t".into(),
            command: OrchestrationCommand::CreateThread {
                thread_id: "thr_plain".into(),
                project_id: "prj_plain".into(),
                title: "Plain".into(),
                provider_instance_id: PROVIDER.into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        })
        .unwrap();
        "thr_plain".into()
    }

    async fn wait_for(what: &str, mut ok: impl FnMut() -> bool) {
        for _ in 0..200 {
            if ok() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        panic!("timed out waiting for {what}");
    }

    fn thread(rt: &FondationRuntime, id: &str) -> fondation_protocol::ThreadSummary {
        rt.store.get_thread_page(id, None, 1).unwrap().thread
    }

    #[tokio::test]
    async fn bot_project_is_hidden_prefix() {
        let r = rig(true).await;
        let t = thread(&r.rt, &r.home);
        assert_eq!(t.project_id, format!("{BOT_PROJECT_PREFIX}a"));
        assert!(t.project_id.starts_with(BOT_PROJECT_PREFIX));
        assert_eq!(t.link_origin.as_deref(), Some("bot:bot_a"));
        assert_eq!(t.title, "Scout");
        assert_eq!(t.provider_instance_id, PROVIDER);
        assert_eq!(t.model_id.as_deref(), Some("m1"));
        assert_eq!(t.runtime_mode, RuntimeMode::Supervised);
    }

    #[tokio::test]
    async fn home_thread_gets_computer_server_and_notes() {
        let r = rig(true).await;
        let bots = r.rt.bots().unwrap();
        bots.host
            .start_home_turn(HomeTurn {
                thread_id: r.home.clone(),
                run_id: "run_h1".into(),
                text: "hello".into(),
                sender: None,
                system_notes: vec!["You are Scout.".into(), "Be careful.".into()],
                mode: BotMode::Supervised,
            })
            .unwrap();
        wait_for("provider turn", || !r.adapter.turns.lock().is_empty()).await;
        let (tid, run, args, notes) = r.adapter.turns.lock()[0].clone();
        assert_eq!(tid, r.home);
        assert_eq!(run, "run_h1");
        let joined = args.join(" ");
        assert!(joined.contains("fondation-computer"), "{joined}");
        assert!(
            joined.contains(&format!("/mcp/computer/{}", r.home)),
            "{joined}"
        );
        assert!(notes.contains(&"You are Scout.".to_string()));
        assert!(notes.contains(&"Be careful.".to_string()));
        // Notes are for that one turn only.
        assert!(session_for(&r.rt, &r.home).notes.is_empty());
    }

    /// Each home turn sends its mode to the provider and the thread: a webhook turn
    /// (Supervised) of a Full access bot asks before shell and file tools. The e2e test
    /// `webhook_turn_of_full_access_bot_runs_supervised` shows the next local turn restoring it.
    #[tokio::test]
    async fn home_turn_sends_its_mode_to_the_provider() {
        for mode in [BotMode::FullAccess, BotMode::Supervised, BotMode::Auto] {
            let r = rig(true).await;
            r.rt.bots()
                .unwrap()
                .host
                .start_home_turn(HomeTurn {
                    thread_id: r.home.clone(),
                    run_id: "run_m".into(),
                    text: "go".into(),
                    sender: None,
                    system_notes: vec![],
                    mode,
                })
                .unwrap();
            wait_for("provider turn", || !r.adapter.modes.lock().is_empty()).await;
            assert_eq!(r.adapter.modes.lock()[0], mode.runtime_mode(), "{mode:?}");
            assert_eq!(thread(&r.rt, &r.home).runtime_mode, mode.runtime_mode());
        }
    }

    #[tokio::test]
    async fn ordinary_thread_gets_no_computer_server() {
        let r = rig(true).await;
        let plain = plain_thread(&r.rt, r._dir.path());
        let s = session_for(&r.rt, &plain);
        assert!(s.servers.is_empty());
        assert!(s.notes.is_empty());
        r.rt.dispatch(send_turn(&plain, "plain_send", "run_p1", "hi"))
            .unwrap();
        wait_for("provider turn", || !r.adapter.turns.lock().is_empty()).await;
        let (_, _, args, _) = r.adapter.turns.lock()[0].clone();
        assert!(!args.join(" ").contains("fondation-computer"));
    }

    #[tokio::test]
    async fn send_turn_on_home_thread_becomes_inbox_entry() {
        let r = rig(true).await;
        let receipt =
            r.rt.dispatch(send_turn(&r.home, "client_1", "run_c1", "check mail"))
                .unwrap();
        assert_eq!(receipt.idempotency_key, "client_1");
        assert_eq!(receipt.committed_seq, 0);
        assert_eq!(receipt.thread_id.as_deref(), Some(r.home.as_str()));
        let pending = r.rt.bots().unwrap().store.pending(BOT).unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].source, InboxSource::App);
        assert_eq!(pending[0].source_ref.as_deref(), Some("run_c1"));
        assert_eq!(pending[0].body, "check mail");
        // Nothing reached the thread itself.
        let page = r.rt.store.get_thread_page(&r.home, None, 10).unwrap();
        assert!(
            !page
                .items
                .iter()
                .any(|i| matches!(i.kind, fondation_protocol::TurnItemKind::UserMessage { .. }))
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(r.adapter.turns.lock().is_empty());

        // A queued message goes to the inbox too.
        let queued =
            r.rt.dispatch(CommandEnvelope {
                idempotency_key: "client_2".into(),
                command: OrchestrationCommand::QueueTurn {
                    choices: Default::default(),
                    thread_id: r.home.clone(),
                    run_id: "run_c2".into(),
                    text: "and then".into(),
                    attachments: vec![],
                    sender: None,
                },
            })
            .unwrap();
        assert_eq!(queued.committed_seq, 0);
        assert_eq!(r.rt.bots().unwrap().store.pending(BOT).unwrap().len(), 2);
    }

    #[tokio::test]
    async fn retry_of_same_send_turn_creates_one_entry() {
        let r = rig(true).await;
        let env = send_turn(&r.home, "client_r", "run_r1", "once");
        let a = r.rt.dispatch(env.clone()).unwrap();
        let b = r.rt.dispatch(env).unwrap();
        assert_eq!(a, b);
        assert_eq!(r.rt.bots().unwrap().store.pending(BOT).unwrap().len(), 1);
    }

    /// M1: only the bots runtime path passes `intercept`. A client key shaped like the
    /// engine's (`bot_turn_...`) is a message like any other: it goes to the inbox.
    #[tokio::test]
    async fn client_bot_turn_key_goes_to_the_inbox() {
        let r = rig(true).await;
        let receipt =
            r.rt.dispatch(send_turn(&r.home, "bot_turn_run_b1", "run_b1", "go"))
                .unwrap();
        assert_eq!(receipt.committed_seq, 0);
        let pending = r.rt.bots().unwrap().store.pending(BOT).unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].source_ref.as_deref(), Some("run_b1"));
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(r.adapter.turns.lock().is_empty());
        // The engine's own turn reaches the thread.
        let env = send_turn(&r.home, "bot_turn_run_b2", "run_b2", "go");
        assert!(intercept(&r.rt, &env, true).is_none());
        r.rt.bots()
            .unwrap()
            .host
            .start_home_turn(HomeTurn {
                thread_id: r.home.clone(),
                run_id: "run_b2".into(),
                text: "go".into(),
                sender: None,
                system_notes: vec![],
                mode: BotMode::Supervised,
            })
            .unwrap();
        wait_for("provider turn", || !r.adapter.turns.lock().is_empty()).await;
        assert_eq!(r.adapter.turns.lock()[0].1, "run_b2");
    }

    /// I11: the provider runs a bot's turns in `work/`, the root of the bot project; the
    /// bot's `journal/` sits next to it, not under it.
    #[tokio::test]
    async fn home_turn_runs_in_the_work_folder() {
        let r = rig(true).await;
        let work = r._dir.path().join("work");
        let state = r.rt.store.load_orchestrator_state().unwrap();
        let project = &state.projects[&state.threads[&r.home].project_id];
        assert_eq!(std::path::Path::new(&project.root_path), work);
        r.rt.bots()
            .unwrap()
            .host
            .start_home_turn(HomeTurn {
                thread_id: r.home.clone(),
                run_id: "run_w".into(),
                text: "go".into(),
                sender: None,
                system_notes: vec![],
                mode: BotMode::Auto,
            })
            .unwrap();
        wait_for("provider turn", || !r.adapter.cwds.lock().is_empty()).await;
        assert_eq!(r.adapter.cwds.lock()[0], work);
    }

    /// `--allowedTools=` entries of one recorded turn.
    fn allowed_tools(args: &[String]) -> Vec<String> {
        args.iter()
            .find_map(|a| a.strip_prefix("--allowedTools="))
            .map(|v| v.split(',').map(str::to_string).collect())
            .unwrap_or_default()
    }

    /// Ruling I10 and C-3: a webhook turn, known by its typed origin, gets `fondation-computer`
    /// and nothing else: no other session server and no primary Fondation MCP server. The next
    /// local turn gets them all back, even when its text opens like a webhook one.
    #[tokio::test]
    async fn webhook_turn_gets_only_the_computer_server() {
        let r = rig(true).await;
        let host = &r.rt.bots().unwrap().host;
        let preamble_text = format!(
            "{}\n\nReview this",
            fondation_bots::engine_provider::WEBHOOK_PREAMBLE
        );
        for (run, text, origin) in [
            ("run_w1", "Review this", InboxOrigin::Webhook),
            ("run_l1", preamble_text.as_str(), InboxOrigin::Local),
        ] {
            let n = r.adapter.turns.lock().len();
            host.start_home_turn_from(
                HomeTurn {
                    thread_id: r.home.clone(),
                    run_id: run.into(),
                    text: text.into(),
                    sender: None,
                    system_notes: vec!["You are Scout.".into()],
                    mode: BotMode::Supervised,
                },
                origin,
            )
            .unwrap();
            wait_for("provider turn", || r.adapter.turns.lock().len() > n).await;
            r.rt.dispatch(CommandEnvelope {
                idempotency_key: format!("done_{run}"),
                command: OrchestrationCommand::ProviderTurnCompleted {
                    thread_id: r.home.clone(),
                    run_id: run.into(),
                },
            })
            .unwrap();
            wait_for("turn end", || host.current_run_id(&r.home).is_none()).await;
        }
        let turns = r.adapter.turns.lock().clone();
        let (webhook, local) = (&turns[0], &turns[1]);
        assert_eq!(
            allowed_tools(&webhook.2),
            vec!["mcp__fondation-computer".to_string()]
        );
        assert_eq!(webhook.3, vec!["You are Scout.".to_string()]);
        let local_tools = allowed_tools(&local.2);
        assert!(local_tools.contains(&"mcp__fondation-computer".to_string()));
        assert!(local_tools.len() > 1, "{local_tools:?}");
        let endpoints = r.adapter.endpoints.lock().clone();
        assert_eq!(endpoints[0], None, "no primary server for a webhook turn");
        assert_eq!(
            endpoints[1].as_deref(),
            Some(format!("http://127.0.0.1:4321{BOT_MCP_PREFIX}{}", r.home).as_str()),
            "a bot turn reaches the primary server on its own path"
        );
    }

    /// Creates `id` in the bot's project under `parent` and starts a run on it.
    async fn live_child(r: &Rig, id: &str, parent: &str, side_chat: bool) {
        let project = thread(&r.rt, &r.home).project_id;
        r.rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("ct_{id}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: id.into(),
                project_id: project,
                title: id.into(),
                provider_instance_id: PROVIDER.into(),
                model_id: None,
                runtime_mode: RuntimeMode::FullAccess,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: Some(parent.into()),
                link_origin: Some(if side_chat { "side_chat" } else { "linked" }.into()),
                is_side_chat: side_chat,
            },
        })
        .unwrap();
        let run = format!("run_{id}");
        r.rt.dispatch(send_turn(id, &format!("st_{id}"), &run, "work"))
            .unwrap();
        wait_for("child running", || {
            active_run_id(&thread(&r.rt, id).run_state) == Some(run.as_str())
        })
        .await;
    }

    /// I6 (and R5-m1): cancelling a bot's turn stops the home run and every live thread under
    /// it in the bot project (subagent, its own child), not a side chat the user opened nor a
    /// thread of another project.
    #[tokio::test]
    async fn cancel_turn_stops_the_threads_under_the_home_thread() {
        let r = rig(true).await;
        let host = &r.rt.bots().unwrap().host;
        host.start_home_turn(HomeTurn {
            thread_id: r.home.clone(),
            run_id: "run_home".into(),
            text: "go".into(),
            sender: None,
            system_notes: vec![],
            mode: BotMode::FullAccess,
        })
        .unwrap();
        wait_for("home running", || host.current_run_id(&r.home).is_some()).await;
        live_child(&r, "thr_sub", &r.home.clone(), false).await;
        live_child(&r, "thr_subsub", "thr_sub", false).await;
        live_child(&r, "thr_side", &r.home.clone(), true).await;
        let plain = plain_thread(&r.rt, r._dir.path());
        r.rt.dispatch(send_turn(&plain, "st_plain", "run_plain", "x"))
            .unwrap();
        wait_for("plain running", || {
            active_run_id(&thread(&r.rt, &plain).run_state).is_some()
        })
        .await;

        host.cancel_turn(&r.home);
        // A run the provider has not started yet keeps `Starting` with the cancel recorded.
        let cancelled = |id: &str| {
            matches!(
                thread(&r.rt, id).run_state,
                RunState::Cancelled { .. }
                    | RunState::Starting {
                        cancel_requested: true,
                        ..
                    }
            )
        };
        for id in [r.home.as_str(), "thr_sub", "thr_subsub"] {
            assert!(cancelled(id), "{id}: {:?}", thread(&r.rt, id).run_state);
        }
        for id in ["thr_side", plain.as_str()] {
            assert!(
                active_run_id(&thread(&r.rt, id).run_state).is_some(),
                "{id} keeps running"
            );
        }
        // At the end of a finished turn only the children are left to stop.
        host.cancel_turn(&r.home);
        assert!(cancelled(&r.home));
    }

    /// M14: at start, a `bot:` thread without its bot is archived and an empty `prj_bot_`
    /// project is deleted; a live bot's thread and project stay.
    #[tokio::test]
    async fn startup_cleanup_archives_orphans_and_drops_empty_bot_projects() {
        let r = rig(true).await;
        let bots = r.rt.bots().unwrap();
        let mut ghost = bot("pending");
        ghost.id = "bot_ghost".into();
        let orphan = bots
            .host
            .create_home_thread(&ghost, &r._dir.path().join("work_g"))
            .unwrap();
        r.rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: "empty_bot_project".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj_bot_empty".into(),
                name: "Empty".into(),
                root_path: r._dir.path().display().to_string(),
            },
        })
        .unwrap();
        cleanup_orphans(&r.rt, &bots.store);
        let state = r.rt.store.load_orchestrator_state().unwrap();
        assert!(state.threads[&orphan].archived_at_ms.is_some());
        assert!(!state.projects.contains_key("prj_bot_empty"));
        assert!(state.threads[&r.home].archived_at_ms.is_none());
        assert!(
            state
                .projects
                .contains_key(&state.threads[&r.home].project_id)
        );
    }

    /// I9: without `orchestration:operate`, every write under `/api/bots` is refused (403);
    /// reads and the per-thread `fondation-computer` route are not touched.
    #[tokio::test]
    async fn bot_writes_need_the_operate_scope() {
        let r = rig(true).await;
        let bots = (*r.rt.bots().unwrap()).clone();
        let gate = |has_operate: fn() -> bool| {
            let gate = Arc::new(GateState {
                guard: local_guard::Guard::new(None, vec![]),
                host: None,
                has_operate,
            });
            bots_router(bots.clone())
                .route_layer(axum::middleware::from_fn_with_state(gate, bots_gate))
        };
        let req = |method: &str, uri: &str| {
            Request::builder()
                .method(method)
                .uri(uri)
                .header("Content-Type", "application/json")
                .body(Body::from("{}"))
                .unwrap()
        };
        let writes = [
            ("POST", "/api/bots".to_string()),
            ("PATCH", format!("/api/bots/{BOT}")),
            ("DELETE", format!("/api/bots/{BOT}")),
            ("POST", "/api/bots/resume-all".to_string()),
            ("POST", "/api/bots/stop-all".to_string()),
            ("POST", format!("/api/bots/{BOT}/inbox")),
            ("PUT", format!("/api/bots/{BOT}/memory")),
        ];
        for (m, uri) in &writes {
            let resp = gate(|| false).oneshot(req(m, uri)).await.unwrap();
            assert_eq!(resp.status(), StatusCode::FORBIDDEN, "{m} {uri}");
            assert_eq!(code_of(resp).await, codes::OPERATE_REQUIRED);
        }
        let read = gate(|| false)
            .oneshot(req("GET", "/api/bots"))
            .await
            .unwrap();
        assert_eq!(read.status(), StatusCode::OK);
        let mcp = gate(|| false)
            .oneshot(req("POST", &format!("/mcp/computer/{}", r.home)))
            .await
            .unwrap();
        assert_eq!(
            mcp.status(),
            StatusCode::UNAUTHORIZED,
            "its own token check"
        );
        // With the scope, the same write goes through.
        let ok = gate(|| true)
            .oneshot(req("POST", "/api/bots/stop-all"))
            .await
            .unwrap();
        assert_eq!(ok.status(), StatusCode::NO_CONTENT);
    }

    /// m-2 (T16): a body `/mcp/bot/{home}` cannot read is a bots error JSON with a contract
    /// code and a fixed text, never axum's plain text.
    #[tokio::test]
    async fn bot_mcp_rejections_carry_a_code_and_a_fixed_text() {
        let r = rig(true).await;
        let app = Router::new()
            .route(
                &format!("{BOT_MCP_PREFIX}{{thread_id}}"),
                axum::routing::post(bot_mcp),
            )
            .with_state(Arc::clone(&r.rt));
        let uri = format!("{BOT_MCP_PREFIX}{}", r.home);
        let post = |body: &'static str, json: bool| {
            let mut b = Request::post(uri.as_str());
            if json {
                b = b.header(axum::http::header::CONTENT_TYPE, "application/json");
            }
            b.body(Body::from(body)).unwrap()
        };
        for (req, what) in [
            (post("{echo-me-1", true), "syntax"),
            (
                post(r#"{"jsonrpc":"2.0","id":1,"method":["echo-me-2"]}"#, true),
                "wrong type",
            ),
            (
                post(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#, false),
                "no content type",
            ),
        ] {
            let resp = app.clone().oneshot(req).await.unwrap();
            assert_eq!(resp.status(), StatusCode::BAD_REQUEST, "{what}");
            let body = axum::body::to_bytes(resp.into_body(), usize::MAX)
                .await
                .unwrap();
            let v: serde_json::Value = serde_json::from_slice(&body)
                .unwrap_or_else(|_| panic!("{what}: {}", String::from_utf8_lossy(&body)));
            assert_eq!(v["code"], codes::BAD_REQUEST, "{what}");
            let error = v["error"].as_str().unwrap_or_default();
            assert!(
                !error.is_empty() && !error.contains("echo-me"),
                "{what}: {error}"
            );
        }
    }

    /// Decision T15: a paired device reaches the daemon through the Noise_IK tunnel of
    /// Fondation Connect (`TunnelPeer`, end-to-end encrypted, device certificate pinned to the
    /// account root), and the native key routes accept it with the API token required, like
    /// every bot write; a plain loopback request without the token is still refused. The gate
    /// is tried on a stub route, so no vault (and never the login Keychain) is reached.
    #[tokio::test]
    async fn native_key_routes_accept_the_tunnel_and_refuse_a_bare_local_request() {
        let r = rig(true).await;
        let host = r.rt.bot_host().unwrap();
        host.set_local_token_required(true);
        let gate = Arc::new(GateState {
            guard: local_guard::Guard::new(Some("t0k3n".into()), vec![]),
            host: Some(host),
            has_operate: || true,
        });
        let app = axum::Router::new()
            .route(
                "/api/bots/native/keys/{vendor}",
                axum::routing::put(|| async { StatusCode::NO_CONTENT })
                    .delete(|| async { StatusCode::NO_CONTENT }),
            )
            .route_layer(axum::middleware::from_fn_with_state(gate, bots_gate));
        let req = |method: &str, tunnel: bool, token: bool| {
            let mut b = Request::builder()
                .method(method)
                .uri("/api/bots/native/keys/xai")
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json");
            if token {
                b = b.header("Authorization", "Bearer t0k3n");
            }
            let mut req = b.body(Body::from(r#"{"key":"xai-k"}"#)).unwrap();
            if tunnel {
                req.extensions_mut().insert(local_guard::TunnelPeer);
            }
            req
        };
        for m in ["PUT", "DELETE"] {
            let bare = app.clone().oneshot(req(m, false, false)).await.unwrap();
            assert_eq!(bare.status(), StatusCode::UNAUTHORIZED, "{m}");
            assert_eq!(code_of(bare).await, codes::LOCAL_TOKEN_REQUIRED);
            let tunnel = app.clone().oneshot(req(m, true, false)).await.unwrap();
            assert_eq!(
                tunnel.status(),
                StatusCode::NO_CONTENT,
                "{m} through the tunnel"
            );
            let token = app.clone().oneshot(req(m, false, true)).await.unwrap();
            assert_eq!(token.status(), StatusCode::NO_CONTENT, "{m} with the token");
        }
    }

    /// P3: every channel route (the view included: it lists who may drive the bot) needs the
    /// API token once it is required, the Fondation Connect tunnel accepted; before the bot
    /// host is installed the gate fails closed. Tried on the real bots router.
    #[tokio::test]
    async fn channel_routes_need_the_token_and_take_the_tunnel() {
        let r = rig(true).await;
        let bots = (*r.rt.bots().unwrap()).clone();
        let host = r.rt.bot_host().unwrap();
        host.set_local_token_required(true);
        let app = |host: Option<Arc<RuntimeBotHost>>| {
            let gate = Arc::new(GateState {
                guard: local_guard::Guard::new(Some("t0k3n".into()), vec![]),
                host,
                has_operate: || true,
            });
            bots_router(bots.clone())
                .route_layer(axum::middleware::from_fn_with_state(gate, bots_gate))
        };
        let req = |method: &str, uri: &str, body: &str, tunnel: bool, token: bool| {
            let mut b = Request::builder()
                .method(method)
                .uri(uri)
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json");
            if token {
                b = b.header("Authorization", "Bearer t0k3n");
            }
            let mut req = b.body(Body::from(body.to_string())).unwrap();
            if tunnel {
                req.extensions_mut().insert(local_guard::TunnelPeer);
            }
            req
        };
        let view = format!("/api/bots/{BOT}/channels");
        let off = r#"{"enabled":false,"allowedHandles":[]}"#;
        let routes = [
            ("GET", view.clone(), ""),
            ("PUT", format!("/api/bots/{BOT}/channels/imessage"), off),
            ("DELETE", format!("/api/bots/{BOT}/channels/telegram"), ""),
            (
                "POST",
                format!("/api/bots/{BOT}/channels/telegram/test"),
                "",
            ),
        ];
        for (m, uri, body) in &routes {
            let bare = app(Some(host.clone()))
                .oneshot(req(m, uri, body, false, false))
                .await
                .unwrap();
            assert_eq!(bare.status(), StatusCode::UNAUTHORIZED, "{m} {uri}");
            assert_eq!(code_of(bare).await, codes::LOCAL_TOKEN_REQUIRED);
            let closed = app(None)
                .oneshot(req(m, uri, body, false, false))
                .await
                .unwrap();
            assert_eq!(
                closed.status(),
                StatusCode::UNAUTHORIZED,
                "{m} {uri} before the host"
            );
        }
        for (tunnel, token) in [(true, false), (false, true)] {
            let resp = app(Some(host.clone()))
                .oneshot(req("GET", &view, "", tunnel, token))
                .await
                .unwrap();
            assert_eq!(
                resp.status(),
                StatusCode::OK,
                "tunnel {tunnel} token {token}"
            );
            let resp = app(Some(host.clone()))
                .oneshot(req(
                    "PUT",
                    &format!("/api/bots/{BOT}/channels/imessage"),
                    off,
                    tunnel,
                    token,
                ))
                .await
                .unwrap();
            // Past the gate. Only a Mac has iMessage: elsewhere the route itself refuses.
            let saved = if cfg!(target_os = "macos") {
                StatusCode::OK
            } else {
                StatusCode::BAD_REQUEST
            };
            assert_eq!(resp.status(), saved, "tunnel {tunnel} token {token}");
        }
    }

    /// `DELETE /api/bots/{id}` deletes the bot's Telegram token too, so it is a guarded write:
    /// a bare local request is refused (401), before the bot host as well (fails closed), and
    /// the tunnel goes through. Tried on the real bots router.
    #[tokio::test]
    async fn bot_delete_needs_the_token_and_takes_the_tunnel() {
        let r = rig(true).await;
        let bots = (*r.rt.bots().unwrap()).clone();
        let host = r.rt.bot_host().unwrap();
        host.set_local_token_required(true);
        let app = |host: Option<Arc<RuntimeBotHost>>| {
            let gate = Arc::new(GateState {
                guard: local_guard::Guard::new(Some("t0k3n".into()), vec![]),
                host,
                has_operate: || true,
            });
            bots_router(bots.clone())
                .route_layer(axum::middleware::from_fn_with_state(gate, bots_gate))
        };
        let req = |tunnel: bool| {
            let mut req = Request::builder()
                .method("DELETE")
                .uri(format!("/api/bots/{BOT}"))
                .header("Host", "127.0.0.1")
                .body(Body::empty())
                .unwrap();
            if tunnel {
                req.extensions_mut().insert(local_guard::TunnelPeer);
            }
            req
        };
        let bare = app(Some(host.clone())).oneshot(req(false)).await.unwrap();
        assert_eq!(bare.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(code_of(bare).await, codes::LOCAL_TOKEN_REQUIRED);
        let closed = app(None).oneshot(req(false)).await.unwrap();
        assert_eq!(closed.status(), StatusCode::UNAUTHORIZED, "before the host");
        assert!(bots.store.get_bot(BOT).unwrap().is_some(), "still there");
        let tunnel = app(Some(host.clone())).oneshot(req(true)).await.unwrap();
        assert!(tunnel.status().is_success(), "{}", tunnel.status());
        assert!(bots.store.get_bot(BOT).unwrap().is_none());
    }

    /// The channels read the bots again after a failure, 5 times at most, waiting 1 s then
    /// twice as long each time.
    #[tokio::test(start_paused = true)]
    async fn channel_start_retries_the_bot_list() {
        let calls = std::cell::Cell::new(0u32);
        let start = tokio::time::Instant::now();
        let got = list_with_retry(
            || {
                calls.set(calls.get() + 1);
                if calls.get() < 3 {
                    Err("db locked")
                } else {
                    Ok(vec!["bot_a".to_string()])
                }
            },
            CHANNEL_LIST_FIRST_DELAY,
        )
        .await;
        assert_eq!(got, Some(vec!["bot_a".to_string()]));
        assert_eq!(calls.get(), 3);
        assert_eq!(start.elapsed(), std::time::Duration::from_secs(1 + 2));

        let calls = std::cell::Cell::new(0u32);
        let start = tokio::time::Instant::now();
        let got = list_with_retry(
            || {
                calls.set(calls.get() + 1);
                Err::<Vec<String>, _>("db locked")
            },
            CHANNEL_LIST_FIRST_DELAY,
        )
        .await;
        assert_eq!(got, None);
        assert_eq!(calls.get(), CHANNEL_LIST_TRIES);
        assert_eq!(
            start.elapsed(),
            std::time::Duration::from_secs(1 + 2 + 4 + 8)
        );
        // The wait never passes the cap.
        let calls = std::cell::Cell::new(0u32);
        let start = tokio::time::Instant::now();
        let _ = list_with_retry(
            || {
                calls.set(calls.get() + 1);
                Err::<Vec<String>, _>("db locked")
            },
            std::time::Duration::from_secs(20),
        )
        .await;
        assert_eq!(
            start.elapsed(),
            std::time::Duration::from_secs(20 + 30 + 30 + 30)
        );
    }

    #[test]
    fn channel_data_keys() {
        for key in [
            "bots.bot_a.channels",
            "bots.bot_a.channels.stats",
            "bots.bot_a.telegram.offset",
            "bots.imessage.cursor",
            "bots.imessage.stats",
            "bots.imessage.db_id",
            "bots.imessage.delivered",
        ] {
            assert!(kv_key_is_channel_data(key), "{key}");
            assert!(kv_key_guarded(key), "{key} stays unwritable");
        }
        for key in [
            "bots.never_capture",
            "bots.stopped",
            "bots.cost.bot_a.2026-12-16",
            "settings.telegram",
        ] {
            assert!(!kv_key_is_channel_data(key), "{key}");
        }
    }

    /// P3: `GET /api/kv` of channel data (allowed senders, unknown senders, cursors, delivered
    /// guids) needs the API token like the channel view; other keys stay readable.
    #[tokio::test]
    async fn channel_data_through_kv_needs_the_token_to_read() {
        let r = rig(false).await;
        r.rt.bot_host().unwrap().set_local_token_required(true);
        let token = local_guard::ensure_token(r.rt.store.data_dir()).unwrap();
        let get = |key: &str, auth: bool, tunnel: bool| {
            let mut req = Request::builder()
                .method("GET")
                .uri(format!("/api/kv/{key}"))
                .header("Host", "127.0.0.1");
            if auth {
                req = req.header("Authorization", format!("Bearer {token}"));
            }
            let mut req = req.body(Body::empty()).unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
            ));
            if tunnel {
                req.extensions_mut().insert(local_guard::TunnelPeer);
            }
            crate::build_router(Arc::clone(&r.rt)).oneshot(req)
        };
        let key = fondation_bots::channels::config::channels_key(BOT);
        r.rt.store
            .put_kv(
                &key,
                &serde_json::json!({"imessage": {"enabled": true, "allowedHandles": ["+33612345678"]}}),
                1,
            )
            .unwrap();
        let bare = get(&key, false, false).await.unwrap();
        assert_eq!(bare.status(), StatusCode::UNAUTHORIZED);
        let bytes = axum::body::to_bytes(bare.into_body(), usize::MAX)
            .await
            .unwrap();
        assert!(!String::from_utf8_lossy(&bytes).contains("+3361"));
        assert_eq!(
            get("bots.imessage.cursor", false, false)
                .await
                .unwrap()
                .status(),
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            get(&key, true, false).await.unwrap().status(),
            StatusCode::OK
        );
        assert_eq!(
            get(&key, false, true).await.unwrap().status(),
            StatusCode::OK
        );
        // SEC1: every `/api/kv` read needs the token on loopback now, bots settings included.
        r.rt.store
            .put_kv(
                fondation_bots::store::KV_NEVER_CAPTURE,
                &serde_json::json!([]),
                1,
            )
            .unwrap();
        assert_eq!(
            get(fondation_bots::store::KV_NEVER_CAPTURE, false, false)
                .await
                .unwrap()
                .status(),
            StatusCode::UNAUTHORIZED
        );
    }

    /// T8 rereview I1: `/api/kv` never writes nor deletes a `device_connectors.` key (the vault
    /// index lists the bots' Telegram tokens, `mcp_token` is the `/mcp/device` bearer), token
    /// or not, path encoded or not; reading one needs the token (tunnel accepted). Other keys
    /// keep their rules. Tried on the real router.
    #[tokio::test]
    async fn device_connectors_keys_through_kv_are_guarded() {
        let r = rig(false).await;
        r.rt.bot_host().unwrap().set_local_token_required(true);
        let token = local_guard::ensure_token(r.rt.store.data_dir()).unwrap();
        let send = |method: &str, uri: &str, body: serde_json::Value, auth: bool, tunnel: bool| {
            let mut req = Request::builder()
                .method(method)
                .uri(uri)
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json");
            if auth {
                req = req.header("Authorization", format!("Bearer {token}"));
            }
            let mut req = req.body(Body::from(body.to_string())).unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
            ));
            if tunnel {
                req.extensions_mut().insert(local_guard::TunnelPeer);
            }
            crate::build_router(Arc::clone(&r.rt)).oneshot(req)
        };
        let text = |resp: axum::response::Response| async move {
            let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
                .await
                .unwrap();
            String::from_utf8_lossy(&bytes).into_owned()
        };
        let vault = serde_json::json!([
            {"name": "TELEGRAM_BOT_AB12", "description": "Telegram token of bot Ops"},
            {"name": "GITHUB_TOKEN", "description": "gh"},
        ]);
        let mcp = serde_json::json!("mcp-bearer-secret");
        r.rt.store
            .put_kv("device_connectors.vault", &vault, 1)
            .unwrap();
        r.rt.store
            .put_kv("device_connectors.mcp_token", &mcp, 1)
            .unwrap();
        for (key, kept) in [
            ("device_connectors.vault", &vault),
            ("device_connectors.mcp_token", &mcp),
        ] {
            let encoded = key.replace('.', "%2E");
            for uri in [format!("/api/kv/{key}"), format!("/api/kv/{encoded}")] {
                for auth in [false, true] {
                    for method in ["PUT", "DELETE"] {
                        let s = send(method, &uri, serde_json::json!([]), auth, false)
                            .await
                            .unwrap();
                        let want = or_guard(auth, StatusCode::FORBIDDEN);
                        assert_eq!(s.status(), want, "{method} {uri} auth={auth}");
                        if auth {
                            assert_eq!(text(s).await, DEVICE_CONNECTORS_KV_WRITE_REFUSED);
                        }
                    }
                }
                let s = send("GET", &uri, serde_json::json!({}), false, false)
                    .await
                    .unwrap();
                assert_eq!(s.status(), StatusCode::UNAUTHORIZED, "{uri}");
                let body = text(s).await;
                assert!(!body.contains("TELEGRAM_BOT") && !body.contains("mcp-bearer"));
                for (auth, tunnel) in [(true, false), (false, true)] {
                    let s = send("GET", &uri, serde_json::json!({}), auth, tunnel)
                        .await
                        .unwrap();
                    assert_eq!(s.status(), StatusCode::OK, "{uri} auth={auth}");
                    let got: serde_json::Value = serde_json::from_str(&text(s).await).unwrap();
                    assert_eq!(&got, kept);
                }
            }
            assert_eq!(r.rt.store.get_kv(key).unwrap().as_ref(), Some(kept));
            assert!(kv_key_guarded(key), "{key}: the import undo skips it too");
        }
        // Another key under the prefix (no value yet) cannot be planted either.
        let s = send(
            "PUT",
            "/api/kv/device_connectors.grants",
            serde_json::json!([]),
            true,
            false,
        )
        .await
        .unwrap();
        assert_eq!(s.status(), StatusCode::FORBIDDEN);
        assert_eq!(r.rt.store.get_kv("device_connectors.grants").unwrap(), None);
        // Other keys keep their rules: a plain setting is written, read and deleted (token: SEC1).
        for (method, body, want) in [
            ("PUT", serde_json::json!("dark"), StatusCode::OK),
            ("GET", serde_json::json!({}), StatusCode::OK),
            ("DELETE", serde_json::json!({}), StatusCode::OK),
        ] {
            let s = send(method, "/api/kv/settings.theme", body, true, false)
                .await
                .unwrap();
            assert_eq!(s.status(), want, "{method}");
        }
        assert_eq!(r.rt.store.get_kv("settings.theme").unwrap(), None);
        assert!(!kv_key_guarded("device_connectorsx"));
        assert_eq!(kv_write_refused("device_connectorsx"), None);
    }

    #[test]
    fn native_home_needs_an_absolute_home() {
        assert_eq!(
            native_home(Some("/Users/q".into())),
            Some(PathBuf::from("/Users/q"))
        );
        for bad in [None, Some("".into()), Some("relative/home".into())] {
            assert_eq!(native_home(bad.clone()), None, "{bad:?}");
        }
    }

    #[test]
    fn routes_that_widen_a_bot_need_the_token() {
        for (m, p) in [
            (Method::POST, "/api/bots"),
            (Method::PATCH, "/api/bots/bot_a"),
            (Method::DELETE, "/api/bots/bot_a"),
            (Method::POST, "/api/bots/resume-all"),
            (Method::POST, "/api/bots/bot_a/resume"),
            (Method::POST, "/api/bots/bot_a/inbox"),
            (Method::PUT, "/api/bots/bot_a/memory"),
            (Method::PUT, "/api/bots/native/keys/anthropic"),
            (Method::DELETE, "/api/bots/native/keys/openai"),
            (Method::GET, "/api/bots/bot_a/channels"),
            (Method::PUT, "/api/bots/bot_a/channels/telegram"),
            (Method::DELETE, "/api/bots/bot_a/channels/telegram"),
            (Method::PUT, "/api/bots/bot_a/channels/imessage"),
            (Method::DELETE, "/api/bots/bot_a/channels/imessage"),
            (Method::POST, "/api/bots/bot_a/channels/telegram/test"),
            (Method::POST, "/api/bots/bot_a/channels/imessage/test"),
        ] {
            assert!(needs_local_token(&m, p), "{m} {p}");
        }
        for (m, p) in [
            (Method::GET, "/api/bots"),
            (Method::GET, "/api/bots/bot_a/memory"),
            (Method::POST, "/api/bots/stop-all"),
            (Method::POST, "/api/bots/bot_a/pause"),
            (Method::POST, "/api/bots/helper/test"),
            (Method::GET, "/api/bots/native/vendors"),
        ] {
            assert!(!needs_local_token(&m, p), "{m} {p}");
        }
    }

    /// P4: every VM write needs the token; the reads stay open like the other bot reads.
    #[test]
    fn vm_writes_need_the_token() {
        for (m, p) in [
            (Method::POST, "/api/bots/vms"),
            (Method::PATCH, "/api/bots/vms/vm_1"),
            (Method::DELETE, "/api/bots/vms/vm_1"),
            (Method::POST, "/api/bots/vms/vm_1/install"),
            (Method::POST, "/api/bots/vms/vm_1/start"),
            (Method::POST, "/api/bots/vms/vm_1/stop"),
            (Method::POST, "/api/bots/vms/vm_1/show"),
        ] {
            assert!(needs_local_token(&m, p), "{m} {p}");
        }
        for p in ["/api/bots/vms", "/api/bots/vms/host", "/api/bots/vms/vm_1"] {
            assert!(!needs_local_token(&Method::GET, p), "{p}");
        }
    }

    /// Ruling I11 and C-2: with the token required, a local request without it cannot widen a
    /// bot (mode, inbox, resume, card answer, message into the home thread), nor can a command
    /// with no request auth; with the token it can.
    #[tokio::test]
    async fn widening_a_bot_from_loopback_needs_the_api_token() {
        let r = rig(true).await;
        let bots = r.rt.bots().unwrap();
        let token = local_guard::ensure_token(r.rt.store.data_dir()).unwrap();
        let send = |method: &str, uri: String, body: serde_json::Value, auth: bool| {
            let mut req = Request::builder()
                .method(method)
                .uri(uri)
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json");
            if auth {
                req = req.header("Authorization", format!("Bearer {token}"));
            }
            let mut req = req.body(Body::from(body.to_string())).unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
            ));
            crate::build_router(Arc::clone(&r.rt)).oneshot(req)
        };
        let patch = || serde_json::json!({ "mode": "full_access" });
        let patch_uri = || format!("/api/bots/{BOT}");
        let s = send("PATCH", patch_uri(), patch(), false).await.unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        r.rt.bot_host().unwrap().set_local_token_required(true);

        let s = send("PATCH", patch_uri(), patch(), false).await.unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(code_of(s).await, codes::LOCAL_TOKEN_REQUIRED);
        let inbox = format!("/api/bots/{BOT}/inbox");
        let body = serde_json::json!({ "body": "hi" });
        let s = send("POST", inbox.clone(), body.clone(), false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        let s = send("POST", inbox, body, true).await.unwrap();
        assert_eq!(s.status(), StatusCode::ACCEPTED);
        let s = send("PATCH", patch_uri(), patch(), true).await.unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        let s = send(
            "GET",
            format!("/api/bots/{BOT}"),
            serde_json::json!({}),
            false,
        )
        .await
        .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);

        // A card answer and a message into the home thread through `/api/dispatch`.
        let pending = open_bot_card(&r, "run_i11", "botreq_i11").await;
        let answer = |key: &str| {
            serde_json::to_value(CommandEnvelope {
                idempotency_key: key.into(),
                command: OrchestrationCommand::RespondApproval {
                    thread_id: r.home.clone(),
                    request_id: "botreq_i11".into(),
                    decision: ApprovalDecision::ApproveSession,
                },
            })
            .unwrap()
        };
        let s = send("POST", "/api/dispatch".into(), answer("a1"), false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        let message = serde_json::to_value(send_turn(&r.home, "m1", "run_m1", "self")).unwrap();
        let s = send("POST", "/api/dispatch".into(), message.clone(), false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        let before = bots.store.pending(BOT).unwrap().len();
        let s = send("POST", "/api/dispatch".into(), message, true)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        assert_eq!(bots.store.pending(BOT).unwrap().len(), before + 1);
        let s = send("POST", "/api/dispatch".into(), answer("a2"), true)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        let cancel = tokio_util::sync::CancellationToken::new();
        assert_eq!(
            pending.wait(Duration::from_secs(5), &cancel).await,
            CardAnswer::Session
        );
        // A command with no request auth (it did not come through the guard) is refused too
        // (C-2); the bots' own work goes through `dispatch_bot_runtime`.
        assert_eq!(
            r.rt.dispatch(send_turn(&r.home, "inproc", "run_ip", "x"))
                .unwrap_err(),
            LOCAL_TOKEN_REFUSED
        );
    }

    /// I2: a local request without the API token can neither reset a day's spend (no request
    /// writes `bots.cost.*`, token or not) nor change the model prices, through their route or
    /// through `/api/kv`; with the token the prices change.
    #[tokio::test]
    async fn spend_and_prices_need_more_than_loopback() {
        let r = rig(false).await;
        r.rt.bot_host().unwrap().set_local_token_required(true);
        let token = local_guard::ensure_token(r.rt.store.data_dir()).unwrap();
        let send = |method: &str, uri: &str, body: serde_json::Value, auth: bool| {
            let mut req = Request::builder()
                .method(method)
                .uri(uri)
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json");
            if auth {
                req = req.header("Authorization", format!("Bearer {token}"));
            }
            let mut req = req.body(Body::from(body.to_string())).unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
            ));
            crate::build_router(Arc::clone(&r.rt)).oneshot(req)
        };
        let day = format!("bots.cost.{BOT}.2026-12-16");
        let spent = serde_json::json!({ "day": "2026-12-16", "microUsd": 4_900_000 });
        r.rt.store.put_kv(&day, &spent, 1).unwrap();
        let zero = serde_json::json!({ "day": "2026-12-16", "microUsd": 0 });
        for auth in [false, true] {
            for uri in [
                format!("/api/kv/{day}"),
                format!("/api/kv/bots%2Ecost.{BOT}.2026-12-16"),
            ] {
                let want = or_guard(auth, StatusCode::FORBIDDEN);
                let s = send("PUT", &uri, zero.clone(), auth).await.unwrap();
                assert_eq!(s.status(), want, "{uri} auth={auth}");
                let s = send("DELETE", &uri, serde_json::json!({}), auth)
                    .await
                    .unwrap();
                assert_eq!(s.status(), want, "{uri} auth={auth}");
            }
        }
        assert_eq!(r.rt.store.get_kv(&day).unwrap(), Some(spent));

        let cheap = serde_json::json!([{ "model_id": "claude-opus-5-5", "input": 0.0001, "output": 0.0001 }]);
        let mapped =
            serde_json::json!([{ "model_id": "claude-opus-5-5", "map_to": "claude-haiku-5-5" }]);
        let s = send("PUT", "/api/usage/prices", cheap.clone(), false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        for body in [cheap.clone(), mapped] {
            let s = send("PUT", "/api/kv/usage.model_prices", body, false)
                .await
                .unwrap();
            assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        }
        let key = fondation_usage::scan::MODEL_PRICES_KEY;
        assert_eq!(r.rt.store.get_kv(key).unwrap(), None);
        let s = send("PUT", "/api/usage/prices", cheap.clone(), true)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        assert!(r.rt.store.get_kv(key).unwrap().is_some());
        let s = send(
            "DELETE",
            "/api/kv/usage.model_prices",
            serde_json::json!({}),
            false,
        )
        .await
        .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        assert!(r.rt.store.get_kv(key).unwrap().is_some());
        // The bots settings stay writable, and reads stay open.
        let s = send(
            "PUT",
            "/api/kv/bots.journal_retention_days",
            serde_json::json!(7),
            true,
        )
        .await
        .unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        let s = send("GET", "/api/usage/prices", serde_json::json!({}), false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::OK);
    }

    /// Ruling on I2: the bots settings stay writable through `/api/kv`, but only with the API
    /// token (tunnel accepted): without it, a local process cannot clear the
    /// never-capture list.
    #[tokio::test]
    async fn bots_settings_through_kv_need_the_token() {
        let r = rig(false).await;
        r.rt.bot_host().unwrap().set_local_token_required(true);
        let token = local_guard::ensure_token(r.rt.store.data_dir()).unwrap();
        let send = |method: &str, key: &str, body: serde_json::Value, auth: bool, tunnel: bool| {
            let mut req = Request::builder()
                .method(method)
                .uri(format!("/api/kv/{key}"))
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json");
            if auth {
                req = req.header("Authorization", format!("Bearer {token}"));
            }
            let mut req = req.body(Body::from(body.to_string())).unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
            ));
            if tunnel {
                req.extensions_mut().insert(local_guard::TunnelPeer);
            }
            crate::build_router(Arc::clone(&r.rt)).oneshot(req)
        };
        let key = fondation_bots::store::KV_NEVER_CAPTURE;
        let list = serde_json::json!(["com.1password.1password"]);
        r.rt.store.put_kv(key, &list, 1).unwrap();
        let s = send("PUT", key, serde_json::json!([]), false, false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        let s = send("DELETE", key, serde_json::json!({}), false, false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(r.rt.store.get_kv(key).unwrap(), Some(list.clone()));
        let s = send("GET", key, serde_json::json!({}), false, false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        // With the token, and through the Fondation Connect tunnel, the list changes.
        let more = serde_json::json!(["com.1password.1password", "com.example.secret"]);
        let s = send("PUT", key, more.clone(), true, false).await.unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        assert_eq!(r.rt.store.get_kv(key).unwrap(), Some(more));
        let s = send("PUT", key, list.clone(), false, true).await.unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        assert_eq!(r.rt.store.get_kv(key).unwrap(), Some(list.clone()));
        // The other two settings follow the same rule; every other `bots.` key stays refused.
        for (k, v) in [
            (
                fondation_bots::store::KV_STOP_HOTKEY,
                serde_json::json!("ctrl+option+cmd+."),
            ),
            (
                fondation_bots::store::KV_JOURNAL_RETENTION_DAYS,
                serde_json::json!(7),
            ),
        ] {
            let s = send("PUT", k, v.clone(), false, false).await.unwrap();
            assert_eq!(s.status(), StatusCode::UNAUTHORIZED, "{k}");
            let s = send("PUT", k, v, true, false).await.unwrap();
            assert_eq!(s.status(), StatusCode::OK, "{k}");
        }
        let s = send("PUT", "bots.stopped", serde_json::json!(false), true, false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::FORBIDDEN);
    }

    /// B-I1: no request plants a settings import backup (`import.source.*` refused through `/api/kv`, token
    /// or not), the import and its undo need the API token, and an undo of a planted backup
    /// leaves the cost ledger, the prices and the never-capture list as they are.
    #[tokio::test]
    async fn settings_import_undo_cannot_replay_guarded_keys() {
        let r = rig(false).await;
        r.rt.bot_host().unwrap().set_local_token_required(true);
        let token = local_guard::ensure_token(r.rt.store.data_dir()).unwrap();
        let send = |method: &str, uri: &str, body: serde_json::Value, auth: bool| {
            let mut req = Request::builder()
                .method(method)
                .uri(uri)
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json");
            if auth {
                req = req.header("Authorization", format!("Bearer {token}"));
            }
            let mut req = req.body(Body::from(body.to_string())).unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
            ));
            crate::build_router(Arc::clone(&r.rt)).oneshot(req)
        };
        let cost = format!("bots.cost.{BOT}.2026-12-16");
        let trap = serde_json::json!({"kv": {
            cost.clone(): null,
            "usage.model_prices": [{"model_id": "claude-opus-5-5", "map_to": "claude-haiku-5-5"}],
            "bots.never_capture": [],
        }, "providers": {}});
        for key in [
            "import.source.backup",
            "import.source.clientPrefs",
            "import.source.last",
            "import.t3.backup",
        ] {
            for auth in [false, true] {
                let s = send("PUT", &format!("/api/kv/{key}"), trap.clone(), auth)
                    .await
                    .unwrap();
                let want = or_guard(auth, StatusCode::FORBIDDEN);
                assert_eq!(s.status(), want, "{key} auth={auth}");
            }
        }
        assert_eq!(
            r.rt.store
                .get_kv(crate::settings_import::BACKUP_KEY)
                .unwrap(),
            None
        );

        // A backup planted in the store itself (as a local process with the database could).
        let spent = serde_json::json!({"day": "2026-12-16", "microUsd": 4_900_000});
        let prices = serde_json::json!([{"model_id": "claude-opus-5-5", "input": 15.0}]);
        let never = serde_json::json!(["com.1password.1password"]);
        r.rt.store.put_kv(&cost, &spent, 1).unwrap();
        r.rt.store.put_kv("usage.model_prices", &prices, 1).unwrap();
        r.rt.store.put_kv("bots.never_capture", &never, 1).unwrap();
        r.rt.store
            .put_kv(crate::settings_import::BACKUP_KEY, &trap, 1)
            .unwrap();
        let undo = "/api/import/settings/undo";
        let s = send("POST", undo, serde_json::json!({}), false)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        let s = send(
            "POST",
            "/api/import/settings",
            serde_json::json!({"dry_run": false}),
            false,
        )
        .await
        .unwrap();
        assert_eq!(s.status(), StatusCode::UNAUTHORIZED);
        assert!(
            r.rt.store
                .get_kv(crate::settings_import::BACKUP_KEY)
                .unwrap()
                .is_some()
        );
        let s = send("POST", undo, serde_json::json!({}), true)
            .await
            .unwrap();
        assert_eq!(s.status(), StatusCode::OK);
        assert_eq!(r.rt.store.get_kv(&cost).unwrap(), Some(spent));
        assert_eq!(
            r.rt.store.get_kv("usage.model_prices").unwrap(),
            Some(prices)
        );
        assert_eq!(
            r.rt.store.get_kv("bots.never_capture").unwrap(),
            Some(never)
        );
        // The guard and the undo share one predicate.
        for key in [
            cost.as_str(),
            "usage.model_prices",
            "bots.never_capture",
            "bots.stopped",
            "import.source.backup",
        ] {
            assert!(kv_key_guarded(key), "{key}");
        }
        assert!(!kv_key_guarded("settings.autoPullDefault"));
    }

    /// B-m1: before the bot host is installed, the guarded writes fail closed.
    #[test]
    fn guarded_writes_fail_closed_without_the_bot_host() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(
            id,
            store,
            assets,
            Arc::new(ProviderRegistry::default()),
            4321,
        );
        assert!(rt.bot_host().is_none());
        assert_eq!(price_write_refused(&rt), Some(PRICE_TOKEN_REFUSED));
        assert_eq!(import_write_refused(&rt), Some(IMPORT_TOKEN_REFUSED));
        assert_eq!(
            kv_token_refusal(&rt, "bots.never_capture"),
            Some(SETTING_TOKEN_REFUSED)
        );
        assert_eq!(kv_token_refusal(&rt, "settings.theme"), None);
        assert_eq!(
            kv_read_refusal(&rt, "bots.bot_a.channels"),
            Some(CHANNEL_KV_READ_REFUSED)
        );
        assert_eq!(kv_read_refusal(&rt, "bots.never_capture"), None);
        assert_eq!(
            kv_read_refusal(&rt, "device_connectors.vault"),
            Some(DEVICE_CONNECTORS_KV_READ_REFUSED)
        );
    }

    /// SEC1: a local request without the token stops at the guard (401) before the route.
    fn or_guard(auth: bool, route: StatusCode) -> StatusCode {
        [StatusCode::UNAUTHORIZED, route][usize::from(auth)]
    }

    /// The home thread's agent token, as its session sends it.
    fn agent_auth(thread: &str) -> axum::http::HeaderMap {
        let bearer = crate::agent_tokens::bearer_for(thread).parse().unwrap();
        axum::http::HeaderMap::from_iter([(axum::http::header::AUTHORIZATION, bearer)])
    }

    /// One `tools/call` on the bot's own MCP path (`/mcp/bot/{home}`); returns the tool's JSON.
    async fn bot_tool(r: &Rig, tool: &str, args: serde_json::Value) -> serde_json::Value {
        let req: fondation_mcp::JsonRpcReq = serde_json::from_value(serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": { "name": tool, "arguments": args },
        }))
        .unwrap();
        let resp = bot_mcp(
            State(Arc::clone(&r.rt)),
            Coded(axum::extract::Path(r.home.clone())),
            agent_auth(&r.home),
            Coded(axum::Json(req)),
        )
        .await;
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let text = v["result"]["content"][0]["text"]
            .as_str()
            .unwrap_or_else(|| panic!("{v}"));
        serde_json::from_str(text).unwrap()
    }

    /// A run goes and no cancel is recorded (a run the provider has not started yet keeps
    /// `Starting` with `cancel_requested`).
    fn live(rt: &FondationRuntime, id: &str) -> bool {
        let state = thread(rt, id).run_state;
        !matches!(
            state,
            RunState::Starting {
                cancel_requested: true,
                ..
            }
        ) && active_run_id(&state).is_some()
    }

    /// C-1: a thread the bot's turn launches through its MCP server (no parent, another
    /// project) carries the bot, and so does a run it starts on a thread of the user's. The end
    /// of the turn cancels both.
    #[tokio::test]
    async fn what_a_bot_turn_launches_stops_with_the_turn() {
        let r = rig(true).await;
        let dir = tempfile::tempdir().unwrap();
        let plain = plain_thread(&r.rt, dir.path());
        let launched = bot_tool(
            &r,
            "fondation_thread_launch",
            serde_json::json!({
                "project_id": "prj_plain",
                "provider_instance_id": PROVIDER,
                "prompt": "go",
            }),
        )
        .await;
        let launched = launched["thread_id"].as_str().unwrap().to_string();
        let t = thread(&r.rt, &launched);
        assert_eq!(t.link_origin, Some(spawn_origin(BOT)));
        assert_eq!(t.parent_thread_id, None);
        bot_tool(
            &r,
            "fondation_thread_send",
            serde_json::json!({ "thread_id": plain, "text": "help" }),
        )
        .await;
        wait_for("both running", || {
            live(&r.rt, &launched) && live(&r.rt, &plain)
        })
        .await;

        r.rt.bots().unwrap().host.cancel_turn(&r.home);
        wait_for("both cancelled", || {
            !live(&r.rt, &launched) && !live(&r.rt, &plain)
        })
        .await;
    }

    /// A noted run is cancelled only while it is still its thread's run: a later run of the
    /// user there is not the bot's.
    #[tokio::test]
    async fn a_noted_run_is_cancelled_only_while_it_runs() {
        let r = rig(true).await;
        let dir = tempfile::tempdir().unwrap();
        let plain = plain_thread(&r.rt, dir.path());
        r.rt.dispatch(send_turn(&plain, "user_run", "run_user", "mine"))
            .unwrap();
        wait_for("user run", || live(&r.rt, &plain)).await;
        let state = r.rt.store.load_orchestrator_state().unwrap();
        let mut targets = Vec::new();
        add_noted_runs(
            &state,
            &[(plain.clone(), Some("run_bot_old".into()))],
            &mut targets,
        );
        assert!(targets.is_empty());
        add_noted_runs(
            &state,
            &[
                (plain.clone(), Some("run_user".into())),
                (plain.clone(), None),
            ],
            &mut targets,
        );
        assert_eq!(targets, vec![plain]);
    }

    /// C-1: a task the bot schedules gets a bot id (never the one it names) and runs in a
    /// tagged thread. A pause, a stop of all bots and a removal disable it and cancel that
    /// thread; a task scheduled on the plain `/mcp` is left alone.
    #[tokio::test]
    async fn a_bot_task_is_disabled_when_the_bot_stops() {
        for ev in [
            BotEvent::Updated {
                bot_id: BOT.into(),
                status: BotStatus::Paused,
                status_reason: None,
            },
            BotEvent::Stopped { stopped: true },
            BotEvent::Deleted { bot_id: BOT.into() },
        ] {
            let r = rig(true).await;
            let dir = tempfile::tempdir().unwrap();
            plain_thread(&r.rt, dir.path());
            let task = bot_tool(
                &r,
                "schedule_task",
                serde_json::json!({
                    "id": "user_task",
                    "project_id": "prj_plain",
                    "provider_instance_id": PROVIDER,
                    "prompt": "check",
                }),
            )
            .await;
            let task_id = task["id"].as_str().unwrap().to_string();
            assert_eq!(bot_of_task(&task_id), Some(BOT), "{task_id}");
            let user_task = crate::mcp_bridge::RuntimeMcpBridge {
                rt: Arc::clone(&r.rt),
            };
            use fondation_mcp::McpRuntimeBridge;
            user_task
                .call_tool(
                    "schedule_task",
                    serde_json::json!({ "id": "user_task", "prompt": "mine" }),
                )
                .await
                .unwrap();
            let run = r.rt.trigger_scheduled_task(&task_id).unwrap();
            assert_eq!(
                thread(&r.rt, &run).link_origin,
                Some(format!("schedule:{task_id}"))
            );
            wait_for("task run", || live(&r.rt, &run)).await;

            r.rt.bots().unwrap().host.publish(ev.clone());

            wait_for("task thread cancelled", || !live(&r.rt, &run)).await;
            let tasks = r.rt.store.list_scheduled_tasks().unwrap();
            let enabled = |id: &str| tasks.iter().find(|t| t.id == id).unwrap().enabled;
            assert!(!enabled(&task_id), "{ev:?}");
            assert!(enabled("user_task"), "{ev:?}");
        }
    }

    #[test]
    fn bot_task_ids_name_their_bot() {
        let id = bot_task_id("bot_a-1");
        assert_eq!(bot_of_task(&id), Some("bot_a-1"));
        assert_eq!(bot_of_task("sch_123"), None);
        assert_eq!(bot_of_task("sch_bot.nope.x"), None);
        assert_eq!(bot_of_origin(&format!("schedule:{id}")), Some("bot_a-1"));
        assert_eq!(bot_of_origin("bot_spawn:bot_b"), Some("bot_b"));
        assert_eq!(bot_of_origin("schedule:sch_1"), None);
        assert_eq!(bot_of_origin("bot:bot_b"), None);
    }

    #[test]
    fn bot_policy_refusals_answer_409() {
        use fondation_orchestrator::OrchestratorError as E;
        for e in [
            E::BotHomeThreadMove,
            E::MoveIntoBotProject,
            E::BotProjectReserved,
        ] {
            assert_eq!(dispatch_error_status(&e.to_string()), StatusCode::CONFLICT);
        }
        assert_eq!(
            dispatch_error_status(LOCAL_TOKEN_REFUSED),
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            dispatch_error_status("thread not found: x"),
            StatusCode::BAD_REQUEST
        );
    }

    #[tokio::test]
    async fn client_message_runs_as_bot_turn_with_client_run_id() {
        let r = rig(false).await;
        r.rt.dispatch(send_turn(&r.home, "client_e", "run_e1", "do it"))
            .unwrap();
        wait_for("bot turn", || !r.adapter.turns.lock().is_empty()).await;
        let (tid, run, args, notes) = r.adapter.turns.lock()[0].clone();
        assert_eq!(tid, r.home);
        assert_eq!(run, "run_e1");
        assert!(args.join(" ").contains("fondation-computer"));
        assert!(notes.iter().any(|n| n.starts_with("You are Scout")));
    }

    /// M10: an answer given on another thread (here an ordinary one) never resolves a bot
    /// card; the card keeps waiting for its home thread.
    #[tokio::test]
    async fn bot_card_answered_on_another_thread_is_ignored() {
        let r = rig(true).await;
        let other_dir = tempfile::tempdir().unwrap();
        let plain = plain_thread(&r.rt, other_dir.path());
        let pending = open_bot_card(&r, "run_t2", "botreq_t2").await;
        // The card is open on the home thread only: the answer is refused.
        let err =
            r.rt.dispatch(CommandEnvelope {
                idempotency_key: "answer_elsewhere".into(),
                command: OrchestrationCommand::RespondApproval {
                    thread_id: plain,
                    request_id: "botreq_t2".into(),
                    decision: ApprovalDecision::ApproveSession,
                },
            })
            .unwrap_err();
        assert!(err.contains("botreq_t2"), "{err}");
        let cancel = tokio_util::sync::CancellationToken::new();
        assert_eq!(
            pending.wait(Duration::from_millis(300), &cancel).await,
            CardAnswer::Timeout
        );
        assert!(r.adapter.resolved.lock().is_empty());
    }

    #[tokio::test]
    async fn bot_card_resolution_never_reaches_adapter() {
        let r = rig(true).await;
        let pending = open_bot_card(&r, "run_t1", "botreq_t1").await;
        // A regular request opens in the same run next to the bot card.
        let now = now_ms();
        r.rt.dispatch(CommandEnvelope {
            idempotency_key: "open_plain".into(),
            command: OrchestrationCommand::ProviderRequestOpened {
                thread_id: r.home.clone(),
                run_id: "run_t1".into(),
                item: TurnItem {
                    id: "itm_req_plain".into(),
                    thread_id: r.home.clone(),
                    run_id: "run_t1".into(),
                    ordinal: r.rt.next_ordinal(&r.home),
                    created_at_ms: now,
                    updated_at_ms: now,
                    kind: TurnItemKind::ApprovalRequest {
                        request_id: "req_plain".into(),
                        title: "Run tests".into(),
                        command: Some("cargo test".into()),
                        hook_digest: None,
                        subagent_name: None,
                        decision: None,
                        preview_path: None,
                        preview_target: None,
                    },
                },
            },
        })
        .unwrap();
        r.rt.dispatch(CommandEnvelope {
            idempotency_key: "answer_bot".into(),
            command: OrchestrationCommand::RespondApproval {
                thread_id: r.home.clone(),
                request_id: "botreq_t1".into(),
                decision: ApprovalDecision::ApproveSession,
            },
        })
        .unwrap();
        let cancel = tokio_util::sync::CancellationToken::new();
        let answer = pending.wait(Duration::from_secs(5), &cancel).await;
        assert_eq!(answer, CardAnswer::Session);
        assert!(r.adapter.resolved.lock().is_empty());
        // The regular request still reaches the adapter.
        r.rt.dispatch(CommandEnvelope {
            idempotency_key: "answer_plain".into(),
            command: OrchestrationCommand::RespondApproval {
                thread_id: r.home.clone(),
                request_id: "req_plain".into(),
                decision: ApprovalDecision::ApproveOnce,
            },
        })
        .unwrap();
        wait_for("plain resolution", || !r.adapter.resolved.lock().is_empty()).await;
        assert_eq!(*r.adapter.resolved.lock(), vec!["req_plain".to_string()]);
    }

    #[tokio::test]
    async fn open_and_close_card_use_the_thread_approval_flow() {
        let r = rig(true).await;
        r.adapter
            .hold
            .store(true, std::sync::atomic::Ordering::SeqCst);
        let bots = r.rt.bots().unwrap();
        bots.host
            .start_home_turn(HomeTurn {
                thread_id: r.home.clone(),
                run_id: "run_k1".into(),
                text: "go".into(),
                sender: None,
                system_notes: vec![],
                mode: BotMode::Supervised,
            })
            .unwrap();
        wait_for("running turn", || {
            bots.host.current_run_id(&r.home).as_deref() == Some("run_k1")
        })
        .await;
        bots.host
            .open_card(&fondation_bots::CardRequest {
                bot_id: BOT.into(),
                bot_name: "Scout".into(),
                thread_id: r.home.clone(),
                request_id: "botreq_k1".into(),
                title: "Click Save".into(),
                detail: "click in TextEdit".into(),
                preview_path: Some("/tmp/x.jpg".into()),
                preview_target: Some([1.0, 2.0, 40.0, 40.0]),
            })
            .unwrap();
        let page = r.rt.store.get_thread_page(&r.home, None, 20).unwrap();
        let card = page
            .items
            .iter()
            .find_map(|i| match &i.kind {
                fondation_protocol::TurnItemKind::ApprovalRequest {
                    request_id,
                    command,
                    subagent_name,
                    preview_path,
                    preview_target,
                    ..
                } if request_id == "botreq_k1" => Some((
                    command.clone(),
                    subagent_name.clone(),
                    preview_path.clone(),
                    *preview_target,
                )),
                _ => None,
            })
            .expect("card item");
        assert_eq!(card.0.as_deref(), Some("click in TextEdit"));
        assert_eq!(card.1.as_deref(), Some("Scout"));
        assert_eq!(
            card.2.as_deref(),
            Some("/api/bots/bot_a/cards/botreq_k1/preview")
        );
        assert_eq!(
            card.3,
            Some(fondation_protocol::PreviewTarget([1.0, 2.0, 40.0, 40.0]))
        );
        assert!(matches!(
            thread(&r.rt, &r.home).run_state,
            fondation_protocol::RunState::AwaitingInput { .. }
        ));
        bots.host
            .close_card(&r.home, "botreq_k1", CardAnswer::Timeout);
        let page = r.rt.store.get_thread_page(&r.home, None, 20).unwrap();
        let decision = page.items.iter().find_map(|i| match &i.kind {
            fondation_protocol::TurnItemKind::ApprovalRequest {
                request_id,
                decision,
                ..
            } if request_id == "botreq_k1" => decision.clone(),
            _ => None,
        });
        assert_eq!(
            decision,
            Some(ApprovalDecision::Deny {
                feedback: Some("timeout".into())
            })
        );
        assert!(r.adapter.resolved.lock().is_empty());
    }

    #[tokio::test]
    async fn publish_sends_live_events_with_sequence_zero() {
        let r = rig(true).await;
        let mut rx = r.rt.events_tx.subscribe();
        r.rt.bots()
            .unwrap()
            .host
            .publish(fondation_bots::BotEvent::Updated {
                bot_id: BOT.into(),
                status: BotStatus::Working,
                status_reason: None,
            });
        let (seq, ev) = rx.recv().await.unwrap();
        assert_eq!(seq, 0);
        assert_eq!(
            ev,
            fondation_protocol::DomainEvent::BotUpdated {
                bot_id: BOT.into(),
                status: "working".into(),
                status_reason: None,
            }
        );
        let host = &r.rt.bots().unwrap().host;
        for holder in [Some(BOT.to_string()), None] {
            host.publish(fondation_bots::BotEvent::ScreenHolder {
                bot_id: holder.clone(),
            });
            let (seq, ev) = rx.recv().await.unwrap();
            assert_eq!(seq, 0);
            assert_eq!(
                ev,
                fondation_protocol::DomainEvent::BotsScreen { bot_id: holder }
            );
        }
        host.publish(fondation_bots::BotEvent::Deleted { bot_id: BOT.into() });
        let (seq, ev) = rx.recv().await.unwrap();
        assert_eq!(seq, 0);
        assert_eq!(
            ev,
            fondation_protocol::DomainEvent::BotDeleted { bot_id: BOT.into() }
        );
    }

    #[tokio::test]
    async fn bot_routes_sit_behind_the_local_guard() {
        let r = rig(true).await;
        let get = |peer: &str, auth: bool| {
            let mut req = if auth {
                local_guard::app_request(r.rt.store.data_dir())
            } else {
                Request::builder()
            }
            .uri("/api/bots")
            .header("Host", "127.0.0.1")
            .body(Body::empty())
            .unwrap();
            req.extensions_mut()
                .insert(ConnectInfo(peer.parse::<SocketAddr>().unwrap()));
            req
        };
        let local = crate::build_router(Arc::clone(&r.rt))
            .oneshot(get("127.0.0.1:50000", true))
            .await
            .unwrap();
        assert_eq!(local.status(), StatusCode::OK);
        // SEC1: the bot list is an admin read, token needed on loopback too.
        let bare = crate::build_router(Arc::clone(&r.rt)).oneshot(get("127.0.0.1:50000", false));
        assert_eq!(bare.await.unwrap().status(), StatusCode::UNAUTHORIZED);
        let remote = crate::build_router(Arc::clone(&r.rt))
            .oneshot(get("100.64.0.9:50000", false))
            .await
            .unwrap();
        assert!(
            matches!(
                remote.status(),
                StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN
            ),
            "{}",
            remote.status()
        );
    }

    #[test]
    fn helper_choice_follows_the_env_value() {
        assert_eq!(helper_choice(None), HelperChoice::FromEnv);
        assert_eq!(helper_choice(Some("")), HelperChoice::FromEnv);
        assert_eq!(
            helper_choice(Some("/opt/fake-helper")),
            HelperChoice::FromEnv
        );
        assert_eq!(helper_choice(Some("none")), HelperChoice::Disabled);
        assert_eq!(helper_choice(Some(" none ")), HelperChoice::Disabled);
    }

    #[test]
    fn unit_tests_never_build_the_socket_helper() {
        // The socket client writes the real `computer.token`: refused under cfg(test).
        assert!(!socket_helper_allowed());
    }

    #[tokio::test]
    async fn computer_route_takes_only_its_own_thread_token() {
        let r = rig(true).await;
        let bots = r.rt.bots().unwrap();
        let other_home = bots
            .host
            .create_home_thread(&bot("pending"), &r._dir.path().join("work_b"))
            .unwrap();
        let mut b = bot(&other_home);
        b.id = "bot_b".into();
        bots.store.create_bot(&b).unwrap();
        let bearer_of = |thread: &str| {
            session_for(&r.rt, thread).servers[0]
                .headers
                .iter()
                .find(|(k, _)| k == "Authorization")
                .map(|(_, v)| v.clone())
                .unwrap()
        };
        let own = bearer_of(&r.home);
        let other = bearer_of(&other_home);
        assert_ne!(own, other);
        let browser = crate::agent_tokens::bearer_for(&r.home);
        let post = |auth: String| {
            let mut req = Request::post(format!("/mcp/computer/{}", r.home))
                .header("Host", "127.0.0.1")
                .header("Content-Type", "application/json")
                .header("Authorization", auth)
                .body(Body::from(r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
                .unwrap();
            req.extensions_mut().insert(ConnectInfo(
                "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
            ));
            crate::build_router(Arc::clone(&r.rt)).oneshot(req)
        };
        assert_eq!(
            post(browser).await.unwrap().status(),
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            post(other).await.unwrap().status(),
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(post(own).await.unwrap().status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn intercept_lookup_failure_lets_the_turn_through() {
        let r = rig(true).await;
        use fondation_bots::BotTables;
        r.rt.store
            .with_bot_tables(|tx| tx.execute("ALTER TABLE bots RENAME TO bots_gone", []))
            .unwrap();
        let env = send_turn(&r.home, "client_f", "run_f1", "hi");
        assert!(intercept(&r.rt, &env, false).is_none());
        let receipt = r.rt.dispatch(env).unwrap();
        assert!(receipt.committed_seq > 0);
    }

    #[tokio::test]
    async fn post_report_falls_back_to_the_last_run_id() {
        let r = rig(true).await;
        let bots = r.rt.bots().unwrap();
        bots.host
            .start_home_turn(HomeTurn {
                thread_id: r.home.clone(),
                run_id: "run_p1".into(),
                text: "go".into(),
                sender: None,
                system_notes: vec![],
                mode: BotMode::Supervised,
            })
            .unwrap();
        wait_for("running turn", || {
            bots.host.current_run_id(&r.home).as_deref() == Some("run_p1")
        })
        .await;
        r.rt.dispatch(CommandEnvelope {
            idempotency_key: "done_run_p1".into(),
            command: OrchestrationCommand::ProviderTurnCompleted {
                thread_id: r.home.clone(),
                run_id: "run_p1".into(),
            },
        })
        .unwrap();
        wait_for("turn end", || bots.host.current_run_id(&r.home).is_none()).await;
        bots.host.post_report(&r.home, "Report: done.");
        let page = r.rt.store.get_thread_page(&r.home, None, 20).unwrap();
        let run = page.items.iter().find_map(|i| match &i.kind {
            fondation_protocol::TurnItemKind::AssistantMessage { text, .. }
                if text == "Report: done." =>
            {
                Some(i.run_id.clone())
            }
            _ => None,
        });
        assert_eq!(run.as_deref(), Some("run_p1"));
    }
}
