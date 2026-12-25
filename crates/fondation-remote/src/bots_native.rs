//! Native bot turns in the daemon (bots P2): the native engine's run host, its hidden provider
//! adapter, its vault access and the key routes.
//!
//! - [`RemoteNativeRunHost`] opens a native turn as an ordinary run of the bot's home thread: it
//!   stages the engine's [`NativeJob`] on the [`NativeBotAdapter`], then sends `SendTurn` on the
//!   bots runtime path with a `bot_turn_` idempotency key, so `bots_glue::intercept` never takes
//!   the engine's own turn to the inbox. The orchestrator then starts the turn on the adapter,
//!   which runs the job with the run's id and event channel: the rows reach the thread through
//!   the same feeder as any provider's.
//! - [`NativeBotAdapter`] is registered under [`NATIVE_INSTANCE_ID`] and hidden: turns reach it
//!   by id, no provider list shows it.
//! - [`VaultSecretSource`] reads the bots' API keys from the device connectors vault.
//! - [`router`] serves `GET /api/bots/native/vendors` and `PUT`/`DELETE
//!   /api/bots/native/keys/{vendor}`, merged by `bots_glue` behind the bots gate. A key is
//!   written only under its vendor's fixed vault entry and is never logged, echoed or returned.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Weak};
use std::time::Duration;

use async_trait::async_trait;
use axum::Router;
use axum::body::Bytes;
use axum::extract::{Path as AxPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, put};
use fondation_bots::coded::Coded;
use fondation_bots::engine_native::{
    NATIVE_TURN_LOST, NATIVE_TURN_NOT_SENT, NATIVE_TURN_NOT_STARTED, NativeJob, NativeRunHost,
    SecretVault,
};
use fondation_bots::{Bot, BotEngine, NativeVendor, TurnOutcome};
use fondation_protocol::{
    CommandEnvelope, ModelDescriptor, OrchestrationCommand, ProviderCapabilities, RuntimeMode,
};
use fondation_providers::{ProviderAdapter, ProviderError, ProviderEvent, TurnRequest};
use parking_lot::Mutex;
use serde_json::json;
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;

use crate::{FondationRuntime, device_connectors};
use fondation_bots::error_codes as codes;

/// Provider instance (and driver kind) of the native bot turns.
pub const NATIVE_INSTANCE_ID: &str = "fondation-native";
const NATIVE_LABEL: &str = "Fondation native";
/// `TurnFailed` code of a native run that has no staged job (the turn did not come from the
/// native engine).
pub const NATIVE_JOB_MISSING: &str = "native_job_missing";
/// `TurnFailed` code of a native turn whose engine failed; the message is the engine's error.
pub const NATIVE_ENGINE_FAILED: &str = "native_engine";
const DAEMON_GONE: &str = "daemon_unavailable";
/// Reason of the `CancelRun` the run host sends when the bot's turn is stopped.
pub const STOP_REASON: &str = "bot_stopped";
/// How long a stopped turn may take to hand its outcome back.
const STOP_GRACE: Duration = Duration::from_secs(5);
/// How long the orchestrator may take to start a native run once `SendTurn` is accepted.
const START_TIMEOUT: Duration = Duration::from_secs(120);
/// Most runs remembered as stopped before they started (see [`Slots::stopped`]).
const MAX_STOPPED: usize = 64;
/// Prefix of the idempotency key of the engine's own `SendTurn` (`bots_glue` P1 marker).
const BOT_TURN_KEY_PREFIX: &str = "bot_turn_";

/// A job waiting for its run: the run id it was sent with, the job, where its outcome goes and
/// who to tell once the run starts.
struct Staged {
    run_id: String,
    job: NativeJob,
    done: oneshot::Sender<TurnOutcome>,
    started: oneshot::Sender<()>,
}

#[derive(Default)]
struct Slots {
    /// Jobs staged by the run host, by home thread, until the orchestrator starts their run.
    pending: HashMap<String, Staged>,
    /// Run id and cancel token of each running job, by home thread.
    running: HashMap<String, (String, CancellationToken)>,
    /// Runs stopped (or given up) while their job was still staged: when the orchestrator
    /// starts one anyway, it ends in silence instead of a `native_job_missing` row.
    stopped: HashSet<String>,
}

impl Slots {
    fn remember_stopped(&mut self, run_id: String) {
        if self.stopped.len() >= MAX_STOPPED {
            self.stopped.clear();
        }
        self.stopped.insert(run_id);
    }
}

/// The thread's running job entry while its job runs: dropped when the job ends, panics or is
/// dropped (T13 m-e). A job that outlived its stop must not take the next run's token with it,
/// so only this run's entry goes.
struct RunningEntry<'a> {
    slots: &'a Mutex<Slots>,
    thread_id: &'a str,
    run_id: &'a str,
}

impl Drop for RunningEntry<'_> {
    fn drop(&mut self) {
        let mut slots = self.slots.lock();
        if slots
            .running
            .get(self.thread_id)
            .is_some_and(|(r, _)| r == self.run_id)
        {
            slots.running.remove(self.thread_id);
        }
    }
}

/// The hidden provider adapter of native bot turns: runs the job the run host staged for the
/// thread. One map lock covers both stages, so a stop never falls between them.
#[derive(Default)]
pub struct NativeBotAdapter {
    slots: Mutex<Slots>,
}

impl NativeBotAdapter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Stages `job` for the next run of `thread_id`. A job still staged there is dropped: its
    /// host then gets [`NATIVE_TURN_LOST`].
    fn stage(&self, thread_id: &str, staged: Staged) {
        self.slots
            .lock()
            .pending
            .insert(thread_id.to_string(), staged);
    }

    /// Takes back the job staged for `thread_id` (its `SendTurn` was refused).
    fn unstage(&self, thread_id: &str) {
        self.slots.lock().pending.remove(thread_id);
    }

    /// Stops the thread's turn: cancels its running job, or ends a staged one as `Interrupted`
    /// (its run, if the orchestrator starts it later, then ends in silence).
    fn stop(&self, thread_id: &str) {
        let staged = {
            let mut slots = self.slots.lock();
            if let Some((_, token)) = slots.running.get(thread_id) {
                token.cancel();
                None
            } else {
                let staged = slots.pending.remove(thread_id);
                if let Some(s) = &staged {
                    slots.remember_stopped(s.run_id.clone());
                }
                staged
            }
        };
        if let Some(s) = staged {
            let _ = s.done.send(TurnOutcome::Interrupted);
        }
    }

    /// Stops the job of `run_id` only: cancels it when it runs, drops it when it is staged
    /// (its run, if started later, ends in silence). Another run's job is left alone.
    fn stop_run(&self, thread_id: &str, run_id: &str) {
        let mut slots = self.slots.lock();
        if let Some((r, token)) = slots.running.get(thread_id)
            && r == run_id
        {
            token.cancel();
            return;
        }
        if slots
            .pending
            .get(thread_id)
            .is_some_and(|s| s.run_id == run_id)
        {
            slots.pending.remove(thread_id);
            slots.remember_stopped(run_id.to_string());
        }
    }

    /// Gives up the job staged for `run_id` on `thread_id` when its run has not started: `true`
    /// when it was still staged (its run, if started later, ends in silence).
    fn abandon(&self, thread_id: &str, run_id: &str) -> bool {
        let mut slots = self.slots.lock();
        if slots
            .pending
            .get(thread_id)
            .is_some_and(|s| s.run_id == run_id)
        {
            slots.pending.remove(thread_id);
            slots.remember_stopped(run_id.to_string());
            true
        } else {
            false
        }
    }

    #[cfg(test)]
    fn is_idle(&self, thread_id: &str) -> bool {
        let slots = self.slots.lock();
        !slots.pending.contains_key(thread_id) && !slots.running.contains_key(thread_id)
    }
}

#[async_trait]
impl ProviderAdapter for NativeBotAdapter {
    fn instance_id(&self) -> &str {
        NATIVE_INSTANCE_ID
    }
    fn label(&self) -> &str {
        NATIVE_LABEL
    }
    fn driver_kind(&self) -> &str {
        NATIVE_INSTANCE_ID
    }
    fn default_model(&self) -> Option<String> {
        None
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        Vec::new()
    }
    fn capabilities(&self) -> ProviderCapabilities {
        // The bot's own mode applies inside the engine; the thread's mode never narrows it.
        ProviderCapabilities {
            supported_runtime_modes: vec![
                RuntimeMode::Supervised,
                RuntimeMode::AutoAcceptEdits,
                RuntimeMode::Auto,
                RuntimeMode::FullAccess,
            ],
            ..ProviderCapabilities::default()
        }
    }
    fn hidden(&self) -> bool {
        true
    }
    async fn health_check(&self) -> (bool, Option<String>) {
        (true, None)
    }

    async fn run_turn(
        &self,
        req: TurnRequest,
        events_tx: mpsc::Sender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let TurnRequest {
            thread_id, run_id, ..
        } = req;
        let token = CancellationToken::new();
        let (staged, stopped) = {
            let mut slots = self.slots.lock();
            let staged = match slots.pending.remove(&thread_id) {
                Some(s) if s.run_id == run_id => {
                    slots
                        .running
                        .insert(thread_id.clone(), (run_id.clone(), token.clone()));
                    Some(s)
                }
                // Another run's job stays staged for its own run.
                Some(other) => {
                    slots.pending.insert(thread_id.clone(), other);
                    None
                }
                None => None,
            };
            let stopped = staged.is_none() && slots.stopped.remove(&run_id);
            (staged, stopped)
        };
        if stopped {
            // Stopped before it started: the start lets a `Starting` run end `Cancelled` (the
            // `CancelRun` already asked for it); nothing else to show.
            let _ = events_tx
                .send(ProviderEvent::TurnStarted { thread_id, run_id })
                .await;
            return Ok(());
        }
        let Some(Staged {
            job, done, started, ..
        }) = staged
        else {
            tracing::warn!("bot_native_job_missing");
            let _ = events_tx
                .send(ProviderEvent::TurnFailed {
                    thread_id,
                    run_id,
                    code: NATIVE_JOB_MISSING.into(),
                    message: "No native bot turn is waiting for this run.".into(),
                    detail: None,
                })
                .await;
            return Ok(());
        };
        let _ = started.send(());
        let _ = events_tx
            .send(ProviderEvent::TurnStarted {
                thread_id: thread_id.clone(),
                run_id: run_id.clone(),
            })
            .await;
        let running = RunningEntry {
            slots: &self.slots,
            thread_id: &thread_id,
            run_id: &run_id,
        };
        let outcome = job(run_id.clone(), events_tx.clone(), token.child_token()).await;
        drop(running);
        match &outcome {
            // The supervisor posts the limit's report itself (`limit_report`) once the turn
            // is back: the run only ends here.
            TurnOutcome::Done { .. } | TurnOutcome::LimitReached(_) => {
                let _ = events_tx
                    .send(ProviderEvent::TurnCompleted {
                        thread_id: thread_id.clone(),
                        run_id: run_id.clone(),
                    })
                    .await;
            }
            TurnOutcome::Failed { error } => {
                let _ = events_tx
                    .send(ProviderEvent::TurnFailed {
                        thread_id: thread_id.clone(),
                        run_id: run_id.clone(),
                        code: NATIVE_ENGINE_FAILED.into(),
                        message: error.clone(),
                        detail: None,
                    })
                    .await;
            }
            // The run is cancelled by the `CancelRun` that stopped it (client or run host).
            TurnOutcome::Interrupted => {}
        }
        let _ = done.send(outcome);
        Ok(())
    }

    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError> {
        self.stop(thread_id);
        Ok(())
    }
}

/// [`NativeRunHost`] over the daemon: each native turn is a run of the bot's home thread.
pub struct RemoteNativeRunHost {
    /// Weak: the runtime holds the bots runtime, which holds the engine and this host.
    rt: Weak<FondationRuntime>,
    adapter: Arc<NativeBotAdapter>,
    /// [`START_TIMEOUT`] (tests shorten it).
    start_timeout: Duration,
}

impl RemoteNativeRunHost {
    pub fn new(rt: &Arc<FondationRuntime>, adapter: Arc<NativeBotAdapter>) -> Self {
        Self {
            rt: Arc::downgrade(rt),
            adapter,
            start_timeout: START_TIMEOUT,
        }
    }

    fn cancel_run(rt: &Arc<FondationRuntime>, thread_id: &str) {
        let sent = rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("bot_native_stop_{}", uuid::Uuid::now_v7().simple()),
            command: OrchestrationCommand::CancelRun {
                thread_id: thread_id.to_string(),
                reason: STOP_REASON.into(),
            },
        });
        if let Err(e) = sent {
            tracing::warn!(error = %e, "bot_native_cancel_failed");
        }
    }
}

#[async_trait]
impl NativeRunHost for RemoteNativeRunHost {
    async fn run(
        &self,
        bot: &Bot,
        entry_text: &str,
        cancel: CancellationToken,
        job: NativeJob,
    ) -> TurnOutcome {
        let Some(rt) = self.rt.upgrade() else {
            return TurnOutcome::Failed {
                error: DAEMON_GONE.into(),
            };
        };
        let BotEngine::Native { model, .. } = &bot.engine else {
            return TurnOutcome::Failed {
                error: fondation_bots::engine_native::ENGINE_MISMATCH_ERROR.into(),
            };
        };
        let thread_id = bot.home_thread_id.clone();
        let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
        let (done, mut outcome_rx) = oneshot::channel();
        let (started, mut started_rx) = oneshot::channel();
        self.adapter.stage(
            &thread_id,
            Staged {
                run_id: run_id.clone(),
                job,
                done,
                started,
            },
        );
        crate::bot_queue::take_files(&rt, &thread_id, &run_id); // one message less waits
        let sent = rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("{BOT_TURN_KEY_PREFIX}{}", uuid::Uuid::now_v7().simple()),
            command: OrchestrationCommand::SendTurn {
                thread_id: thread_id.clone(),
                run_id: run_id.clone(),
                text: entry_text.to_string(),
                attachments: vec![],
                model_id: Some(model.clone()),
                provider_instance_id: Some(NATIVE_INSTANCE_ID.into()),
                runtime_mode: None,
                interaction_mode: None,
                model_options: None,
                sender: None,
            },
        });
        // Until the turn hands its outcome back here: dropping this future (the supervisor
        // aborted the engine task) stops the job and closes the run (T13 m-f).
        let mut open = OpenRun {
            rt: &rt,
            adapter: &self.adapter,
            thread_id: &thread_id,
            run_id: &run_id,
            armed: true,
        };
        if let Err(e) = sent {
            open.armed = false;
            self.adapter.unstage(&thread_id);
            tracing::warn!(bot_id = %bot.id, "bot_native_send_turn_failed");
            return TurnOutcome::Failed {
                error: format!("{NATIVE_TURN_NOT_SENT}: {e}"),
            };
        }
        let start_deadline = tokio::time::sleep(self.start_timeout);
        tokio::pin!(start_deadline);
        let mut started = false;
        let outcome = loop {
            tokio::select! {
                got = &mut outcome_rx => {
                    open.armed = false;
                    let got: Result<TurnOutcome, oneshot::error::RecvError> = got;
                    break got.unwrap_or_else(|_| TurnOutcome::Failed {
                        error: NATIVE_TURN_LOST.into(),
                    });
                }
                () = cancel.cancelled() => {
                    open.armed = false;
                    self.adapter.stop(&thread_id);
                    Self::cancel_run(&rt, &thread_id);
                    if tokio::time::timeout(STOP_GRACE, outcome_rx).await.is_err() {
                        tracing::warn!(bot_id = %bot.id, "bot_native_stop_slow");
                    }
                    return TurnOutcome::Interrupted;
                }
                // Any answer ends the wait for the start: a dropped job also ends `outcome_rx`.
                _ = &mut started_rx, if !started => started = true,
                () = &mut start_deadline, if !started => {
                    if self.adapter.abandon(&thread_id, &run_id) {
                        open.armed = false;
                        tracing::warn!(bot_id = %bot.id, "bot_native_run_not_started");
                        Self::cancel_run(&rt, &thread_id);
                        return TurnOutcome::Failed {
                            error: format!(
                                "{NATIVE_TURN_NOT_STARTED}: the run did not start in {} s",
                                self.start_timeout.as_secs()
                            ),
                        };
                    }
                    // Taken by its run just now.
                    started = true;
                }
            }
        };
        // A run the loop ended on its own stop (turn token) is still open: close it. After a
        // client's stop the run is already cancelled and this changes nothing. A job that ended
        // without an outcome (its run task stopped on an internal error) left its run open too.
        let lost = matches!(&outcome, TurnOutcome::Failed { error } if error == NATIVE_TURN_LOST);
        if lost || matches!(outcome, TurnOutcome::Interrupted) {
            Self::cancel_run(&rt, &thread_id);
        }
        outcome
    }
}

/// A native turn's run while `run` waits for it. Dropped armed (the `run` future was dropped
/// before the outcome came back), it stops the job of this run and closes the run.
struct OpenRun<'a> {
    rt: &'a Arc<FondationRuntime>,
    adapter: &'a NativeBotAdapter,
    thread_id: &'a str,
    run_id: &'a str,
    armed: bool,
}

impl Drop for OpenRun<'_> {
    fn drop(&mut self) {
        if self.armed {
            tracing::warn!("bot_native_run_dropped");
            self.adapter.stop_run(self.thread_id, self.run_id);
            // `CancelRun` names a thread, not a run: sent only while this run is the thread's
            // current one, so a late drop never cancels the next turn's run (review T13 m2).
            if thread_runs(self.rt, self.thread_id, self.run_id) {
                RemoteNativeRunHost::cancel_run(self.rt, self.thread_id);
            }
        }
    }
}

/// True when `run_id` is the run in progress on `thread_id` (starting, running, waiting...).
fn thread_runs(rt: &FondationRuntime, thread_id: &str, run_id: &str) -> bool {
    use fondation_protocol::RunState;
    let Ok(state) = rt.store.load_orchestrator_state() else {
        tracing::warn!("bot_native_run_state_unreadable");
        return false;
    };
    let Some(thread) = state.threads.get(thread_id) else {
        return false;
    };
    match &thread.run_state {
        RunState::Starting { run_id: r, .. }
        | RunState::Running { run_id: r, .. }
        | RunState::AwaitingInput { run_id: r, .. }
        | RunState::Compacting { run_id: r, .. }
        | RunState::PausedUsageLimit { run_id: r, .. }
        | RunState::AwaitingCheckpoint { run_id: r, .. } => r == run_id,
        RunState::Idle
        | RunState::Completed { .. }
        | RunState::Cancelled { .. }
        | RunState::Failed { .. } => false,
    }
}

/// [`SecretVault`] over the device connectors vault (the login Keychain in the daemon).
pub struct VaultSecretSource;

const VAULT_UNAVAILABLE: &str = "vault_unavailable";

impl SecretVault for VaultSecretSource {
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        device_connectors::installed()
            .ok_or_else(|| VAULT_UNAVAILABLE.to_string())?
            .vault_secret(name)
    }
    fn put(&self, name: &str, value: &str, description: &str) -> Result<(), String> {
        device_connectors::installed()
            .ok_or_else(|| VAULT_UNAVAILABLE.to_string())?
            .vault_put(name, value, description)
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        device_connectors::installed()
            .ok_or_else(|| VAULT_UNAVAILABLE.to_string())?
            .vault_delete(name)
            .map(|_| ())
    }
}

/// Registers the hidden adapter in the runtime's providers and returns it.
pub fn install(rt: &Arc<FondationRuntime>) -> Arc<NativeBotAdapter> {
    let adapter = Arc::new(NativeBotAdapter::new());
    rt.providers.register(adapter.clone());
    adapter
}

/// The native key routes. `bots_glue` merges them behind the bots gate (writes need
/// `orchestration:operate`, and the API token once it is required).
pub fn router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/bots/native/vendors", get(list_vendors))
        .route(
            "/api/bots/native/keys/{vendor}",
            put(put_key).delete(delete_key),
        )
}

/// A bots route refusal with its stable code (`fondation_bots::error_codes`, contract in
/// `docs/bots/error-codes.json`). The one helper of the remote crate's bots routes.
pub(crate) fn coded_error(status: StatusCode, code: &str, msg: &str) -> Response {
    debug_assert!(codes::is_contract(code, status.as_u16()), "{code} {status}");
    (status, axum::Json(codes::body(code, msg))).into_response()
}

const UNKNOWN_VENDOR: &str = "Unknown vendor";
const NO_VAULT: &str = "The vault is not ready yet";
const VAULT_FAILED: &str = "The vault could not store the key; try again";
const VAULT_DELETE_FAILED: &str = "The vault could not remove the key; try again";
const BAD_KEY_BODY: &str = "The body must be {\"key\": \"...\"}";
const BAD_KEY_CHARS: &str = "The key must be one line of printable characters, without spaces";
const BAD_KEY_SIZE: &str = "The key must be 1 to 16384 characters";
/// Longest key the vault takes (`vault_put`).
const MAX_KEY_BYTES: usize = 16 * 1024;

/// `GET /api/bots/native/vendors`: each vendor, its models and whether its key is stored
/// (from the vault's names, never a value).
async fn list_vendors(State(_rt): State<Arc<FondationRuntime>>) -> Response {
    let names: Vec<String> = device_connectors::installed()
        .map(|h| h.vault_list().into_iter().map(|e| e.name).collect())
        .unwrap_or_default();
    let list: Vec<_> = NativeVendor::ALL
        .into_iter()
        .map(|v| {
            json!({
                "vendor": v.slug(),
                "label": v.label(),
                "models": v.models(),
                "defaultModel": v.default_model(),
                "secretId": v.vault_name(),
                "hasKey": names.iter().any(|n| n == v.vault_name()),
            })
        })
        .collect();
    axum::Json(list).into_response()
}

/// `PUT /api/bots/native/keys/{vendor}` `{"key": "..."}`: stores the key under the vendor's
/// fixed entry. The body is parsed here so no parser message can carry the key.
async fn put_key(
    State(_rt): State<Arc<FondationRuntime>>,
    Coded(AxPath(vendor)): Coded<AxPath<String>>,
    body: Bytes,
) -> Response {
    let Some(vendor) = NativeVendor::from_slug(&vendor) else {
        return coded_error(StatusCode::NOT_FOUND, codes::UNKNOWN_VENDOR, UNKNOWN_VENDOR);
    };
    let key = match serde_json::from_slice::<serde_json::Value>(&body) {
        Ok(serde_json::Value::Object(mut m)) => match m.remove("key") {
            Some(serde_json::Value::String(k)) => k,
            _ => return coded_error(StatusCode::BAD_REQUEST, codes::BAD_KEY_BODY, BAD_KEY_BODY),
        },
        _ => return coded_error(StatusCode::BAD_REQUEST, codes::BAD_KEY_BODY, BAD_KEY_BODY),
    };
    // Pasted keys may come with spaces or a line break around them, never inside: each turn
    // sends the key in a header, where a control character or a space would break it.
    let key = key.trim();
    if key.is_empty() || key.len() > MAX_KEY_BYTES {
        return coded_error(StatusCode::BAD_REQUEST, codes::BAD_KEY, BAD_KEY_SIZE);
    }
    if !key.bytes().all(|b| b.is_ascii_graphic()) {
        return coded_error(StatusCode::BAD_REQUEST, codes::BAD_KEY, BAD_KEY_CHARS);
    }
    let Some(hub) = device_connectors::installed() else {
        return coded_error(
            StatusCode::SERVICE_UNAVAILABLE,
            codes::VAULT_UNAVAILABLE,
            NO_VAULT,
        );
    };
    let description = format!("Bot API key ({})", vendor.label());
    // Every rule of `vault_put` (fixed name, size) is checked above: what fails now is the
    // vault itself (the keychain), never the client's input.
    match hub.vault_put(vendor.vault_name(), key, &description) {
        Ok(()) => {
            tracing::info!(vendor = vendor.slug(), "bot_native_key_saved");
            StatusCode::NO_CONTENT.into_response()
        }
        Err(_) => {
            tracing::warn!(vendor = vendor.slug(), "bot_native_key_store_failed");
            coded_error(
                StatusCode::SERVICE_UNAVAILABLE,
                codes::VAULT_UNAVAILABLE,
                VAULT_FAILED,
            )
        }
    }
}

/// `DELETE /api/bots/native/keys/{vendor}`: removes the vendor's fixed entry.
async fn delete_key(
    State(_rt): State<Arc<FondationRuntime>>,
    Coded(AxPath(vendor)): Coded<AxPath<String>>,
) -> Response {
    let Some(vendor) = NativeVendor::from_slug(&vendor) else {
        return coded_error(StatusCode::NOT_FOUND, codes::UNKNOWN_VENDOR, UNKNOWN_VENDOR);
    };
    let Some(hub) = device_connectors::installed() else {
        return coded_error(
            StatusCode::SERVICE_UNAVAILABLE,
            codes::VAULT_UNAVAILABLE,
            NO_VAULT,
        );
    };
    match hub.vault_delete(vendor.vault_name()) {
        Ok(_) => {
            tracing::info!(vendor = vendor.slug(), "bot_native_key_deleted");
            StatusCode::NO_CONTENT.into_response()
        }
        Err(e) => {
            tracing::warn!(vendor = vendor.slug(), error = %e, "bot_native_key_delete_failed");
            coded_error(
                StatusCode::SERVICE_UNAVAILABLE,
                codes::VAULT_UNAVAILABLE,
                VAULT_DELETE_FAILED,
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures_util::FutureExt;

    fn req(thread_id: &str, run_id: &str) -> TurnRequest {
        TurnRequest {
            thread_id: thread_id.into(),
            run_id: run_id.into(),
            cwd: ".".into(),
            text: "go".into(),
            model_id: None,
            provider_session_id: None,
            runtime_mode: RuntimeMode::FullAccess,
            interaction_mode: Default::default(),
            mcp_endpoint_url: None,
            session_mcp: Default::default(),
            handoff_context: None,
            memory_context: None,
            model_options: None,
            env: vec![],
            lost_session_replay: None,
        }
    }

    fn staged(run_id: &str, job: NativeJob) -> (Staged, oneshot::Receiver<TurnOutcome>) {
        let (done, rx) = oneshot::channel();
        let (started, _) = oneshot::channel();
        (
            Staged {
                run_id: run_id.into(),
                job,
                done,
                started,
            },
            rx,
        )
    }

    async fn wait_running(a: &NativeBotAdapter, run_id: &str) {
        for _ in 0..2000 {
            if a.slots.lock().running.values().any(|(r, _)| r == run_id) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        panic!("{run_id} never ran");
    }

    /// M1: a stop right after `SendTurn` (job still staged) leaves no `native_job_missing` row
    /// when the orchestrator starts the run anyway: only the start, which ends it cancelled.
    #[tokio::test]
    async fn run_stopped_before_it_started_ends_in_silence() {
        let a = NativeBotAdapter::new();
        let (s, done) = staged(
            "run_1",
            Box::new(|_, _, _| async { panic!("must not run") }.boxed()),
        );
        a.stage("thr_1", s);
        a.stop("thr_1");
        assert_eq!(done.await.unwrap(), TurnOutcome::Interrupted);
        let (tx, mut rx) = fondation_providers::event_channel();
        a.run_turn(req("thr_1", "run_1"), tx).await.unwrap();
        let events = drain(&mut rx);
        assert_eq!(events.len(), 1, "{events:?}");
        assert!(
            matches!(&events[0], ProviderEvent::TurnStarted { run_id, .. } if run_id == "run_1")
        );
        // Remembered once: a second start of the same run is a missing job again.
        assert!(a.slots.lock().stopped.is_empty());
    }

    /// M2: a job that outlives its stop (the host gave up after `STOP_GRACE`) does not take the
    /// next run's token with it: a later stop still reaches the next run.
    #[tokio::test]
    async fn stale_job_keeps_the_next_runs_token() {
        let a = Arc::new(NativeBotAdapter::new());
        let release = Arc::new(tokio::sync::Notify::new());
        let held = release.clone();
        let (s1, done1) = staged(
            "run_1",
            Box::new(move |_, _, _| {
                async move {
                    held.notified().await;
                    TurnOutcome::Interrupted
                }
                .boxed()
            }),
        );
        a.stage("thr_1", s1);
        let (tx, _rx) = fondation_providers::event_channel();
        let first = {
            let (a, tx) = (a.clone(), tx.clone());
            tokio::spawn(async move { a.run_turn(req("thr_1", "run_1"), tx).await })
        };
        wait_running(&a, "run_1").await;
        a.stop("thr_1");

        let (s2, done2) = staged(
            "run_2",
            Box::new(|_, _, cancel| {
                async move {
                    cancel.cancelled().await;
                    TurnOutcome::Interrupted
                }
                .boxed()
            }),
        );
        a.stage("thr_1", s2);
        let second = {
            let a = a.clone();
            tokio::spawn(async move { a.run_turn(req("thr_1", "run_2"), tx).await })
        };
        wait_running(&a, "run_2").await;
        release.notify_one();
        first.await.unwrap().unwrap();
        assert_eq!(done1.await.unwrap(), TurnOutcome::Interrupted);

        a.stop("thr_1");
        tokio::time::timeout(Duration::from_secs(5), second)
            .await
            .expect("the next run's job got the stop")
            .unwrap()
            .unwrap();
        assert_eq!(done2.await.unwrap(), TurnOutcome::Interrupted);
        assert!(a.is_idle("thr_1"));
    }

    fn native_bot(home: &str) -> Bot {
        Bot {
            id: "bot_n".into(),
            name: "Native".into(),
            avatar: "N".into(),
            persona: "p".into(),
            engine: BotEngine::Native {
                vendor: NativeVendor::Anthropic,
                model: "claude-opus-5-5".into(),
                secret_id: "BOT_ANTHROPIC_API_KEY".into(),
            },
            mode: fondation_bots::BotMode::FullAccess,
            workspace: fondation_bots::BotWorkspace::Session,
            policy: Default::default(),
            limits: Default::default(),
            home_thread_id: home.into(),
            status: fondation_bots::BotStatus::Idle,
            status_reason: None,
            created_at: 1,
            updated_at: 1,
        }
    }

    /// A runtime over `reg` with the thread `thread_id` of `provider` in its own project.
    fn runtime_with_threads(
        dir: &std::path::Path,
        reg: Arc<fondation_providers::ProviderRegistry>,
        threads: &[(&str, &str)],
    ) -> Arc<FondationRuntime> {
        use fondation_auth::{AssetStore, HostIdentity};
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(fondation_store::FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, reg, 4321);
        rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: "p".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj_n".into(),
                name: "N".into(),
                root_path: dir.display().to_string(),
            },
        })
        .unwrap();
        for (thread_id, provider) in threads {
            rt.dispatch_bot_runtime(CommandEnvelope {
                idempotency_key: format!("t_{thread_id}"),
                command: OrchestrationCommand::CreateThread {
                    thread_id: thread_id.to_string(),
                    project_id: "prj_n".into(),
                    title: "N".into(),
                    provider_instance_id: provider.to_string(),
                    model_id: Some("claude-opus-5-5".into()),
                    runtime_mode: RuntimeMode::FullAccess,
                    interaction_mode: Default::default(),
                    use_worktree: false,
                    base_branch: None,
                    parent_thread_id: None,
                    link_origin: None,
                    is_side_chat: false,
                },
            })
            .unwrap();
        }
        rt
    }

    fn run_state(rt: &FondationRuntime, thread_id: &str) -> fondation_protocol::RunState {
        rt.store.load_orchestrator_state().unwrap().threads[thread_id]
            .run_state
            .clone()
    }

    /// M5: `SendTurn` accepted but the run never reaches the adapter (here: no adapter under
    /// the native id): the host gives the job up after its start timeout and fails the turn.
    #[tokio::test]
    async fn run_that_never_starts_fails_and_is_cleaned_up() {
        let dir = tempfile::tempdir().unwrap();
        let reg = Arc::new(fondation_providers::ProviderRegistry::default());
        let rt = runtime_with_threads(dir.path(), reg, &[("thr_n", NATIVE_INSTANCE_ID)]);
        let adapter = Arc::new(NativeBotAdapter::new());
        let mut host = RemoteNativeRunHost::new(&rt, adapter.clone());
        host.start_timeout = Duration::from_millis(300);
        let out = host
            .run(
                &native_bot("thr_n"),
                "go",
                CancellationToken::new(),
                Box::new(|_, _, _| async { panic!("must not run") }.boxed()),
            )
            .await;
        let TurnOutcome::Failed { error } = out else {
            panic!("{out:?}")
        };
        assert!(error.starts_with(NATIVE_TURN_NOT_STARTED), "{error}");
        assert!(adapter.is_idle("thr_n"));
        // A late start of that run ends in silence.
        let run_id = adapter.slots.lock().stopped.iter().next().cloned().unwrap();
        let (tx, mut rx) = fondation_providers::event_channel();
        adapter.run_turn(req("thr_n", &run_id), tx).await.unwrap();
        let events = drain(&mut rx);
        assert!(
            matches!(events.as_slice(), [ProviderEvent::TurnStarted { .. }]),
            "{events:?}"
        );
    }

    fn drain(rx: &mut mpsc::Receiver<ProviderEvent>) -> Vec<ProviderEvent> {
        let mut out = vec![];
        while let Ok(ev) = rx.try_recv() {
            out.push(ev);
        }
        out
    }

    #[tokio::test]
    async fn run_maps_each_outcome() {
        let cases = [
            (TurnOutcome::Done { report: "r".into() }, "completed"),
            (
                TurnOutcome::LimitReached("max_cost_usd_per_day".into()),
                "completed",
            ),
            (
                TurnOutcome::Failed {
                    error: "missing_api_key: x".into(),
                },
                "failed",
            ),
            (TurnOutcome::Interrupted, "none"),
        ];
        for (outcome, want) in cases {
            let a = NativeBotAdapter::new();
            let given = outcome.clone();
            let (s, done) = staged(
                "run_1",
                Box::new(move |run_id, _tx, _c| {
                    assert_eq!(run_id, "run_1");
                    async move { given }.boxed()
                }),
            );
            a.stage("thr_1", s);
            let (tx, mut rx) = fondation_providers::event_channel();
            a.run_turn(req("thr_1", "run_1"), tx).await.unwrap();
            let events = drain(&mut rx);
            assert!(
                matches!(&events[0], ProviderEvent::TurnStarted { run_id, .. } if run_id == "run_1")
            );
            let last = events.get(1);
            match want {
                "completed" => assert!(matches!(last, Some(ProviderEvent::TurnCompleted { .. }))),
                "failed" => assert!(matches!(
                    last,
                    Some(ProviderEvent::TurnFailed { code, message, .. })
                        if code == NATIVE_ENGINE_FAILED && message == "missing_api_key: x"
                )),
                _ => assert!(last.is_none(), "{events:?}"),
            }
            // A limit's report is the supervisor's: no row here.
            assert_eq!(events.len(), if want == "none" { 1 } else { 2 });
            assert_eq!(done.await.unwrap(), outcome);
            assert!(a.is_idle("thr_1"));
        }
    }

    #[tokio::test]
    async fn run_without_a_staged_job_fails() {
        let a = NativeBotAdapter::new();
        let (s, _done) = staged(
            "run_other",
            Box::new(|_, _, _| async { TurnOutcome::Interrupted }.boxed()),
        );
        a.stage("thr_1", s);
        let (tx, mut rx) = fondation_providers::event_channel();
        a.run_turn(req("thr_1", "run_1"), tx.clone()).await.unwrap();
        a.run_turn(req("thr_2", "run_2"), tx).await.unwrap();
        let events = drain(&mut rx);
        assert_eq!(events.len(), 2);
        for ev in events {
            assert!(
                matches!(ev, ProviderEvent::TurnFailed { code, .. } if code == NATIVE_JOB_MISSING)
            );
        }
        // The other run's job is still staged.
        assert!(!a.is_idle("thr_1"));
    }

    #[tokio::test]
    async fn cancel_turn_stops_a_running_or_staged_job() {
        let a = Arc::new(NativeBotAdapter::new());
        let (s, done) = staged(
            "run_1",
            Box::new(|_, _, cancel| {
                async move {
                    cancel.cancelled().await;
                    TurnOutcome::Interrupted
                }
                .boxed()
            }),
        );
        a.stage("thr_1", s);
        let (tx, _rx) = fondation_providers::event_channel();
        let runner = {
            let a = a.clone();
            tokio::spawn(async move { a.run_turn(req("thr_1", "run_1"), tx).await })
        };
        while a.slots.lock().running.is_empty() {
            tokio::task::yield_now().await;
        }
        a.cancel_turn("thr_1").await.unwrap();
        runner.await.unwrap().unwrap();
        assert_eq!(done.await.unwrap(), TurnOutcome::Interrupted);

        // Staged but not started: ended as interrupted, never run.
        let (s, done) = staged(
            "run_2",
            Box::new(|_, _, _| async { panic!("must not run") }.boxed()),
        );
        a.stage("thr_1", s);
        a.cancel_turn("thr_1").await.unwrap();
        assert_eq!(done.await.unwrap(), TurnOutcome::Interrupted);
        assert!(a.is_idle("thr_1"));
    }

    #[test]
    fn adapter_is_hidden_under_its_id() {
        let a = NativeBotAdapter::new();
        assert!(a.hidden());
        assert_eq!(a.instance_id(), NATIVE_INSTANCE_ID);
        assert_eq!(a.driver_kind(), NATIVE_INSTANCE_ID);
        assert_eq!(a.label(), "Fondation native");
    }

    /// T12 m4: a job whose run task stops on an internal error (here: a panic) hands no
    /// outcome back: the turn fails `native_turn_lost` and its run is closed, not left running.
    #[tokio::test]
    async fn lost_job_fails_the_turn_and_closes_its_run() {
        let dir = tempfile::tempdir().unwrap();
        let reg = Arc::new(fondation_providers::ProviderRegistry::default());
        let adapter = Arc::new(NativeBotAdapter::new());
        reg.register(adapter.clone());
        let rt = runtime_with_threads(dir.path(), reg, &[("thr_n", NATIVE_INSTANCE_ID)]);
        let host = RemoteNativeRunHost::new(&rt, adapter.clone());
        let out = host
            .run(
                &native_bot("thr_n"),
                "go",
                CancellationToken::new(),
                Box::new(|_, _, _| async { panic!("job panics") }.boxed()),
            )
            .await;
        assert_eq!(
            out,
            TurnOutcome::Failed {
                error: NATIVE_TURN_LOST.into()
            }
        );
        wait_cancelled(&rt, "thr_n").await;
        // T13 m-e: the panicked job does not keep its token as the thread's running job.
        assert!(adapter.slots.lock().running.is_empty());
    }

    async fn wait_cancelled(rt: &FondationRuntime, thread_id: &str) {
        for _ in 0..200 {
            if matches!(
                run_state(rt, thread_id),
                fondation_protocol::RunState::Cancelled { .. }
            ) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("run left open: {:?}", run_state(rt, thread_id));
    }

    /// T13 m-f: a turn whose `run` future is dropped (the supervisor aborted the engine task)
    /// stops its job and closes its run.
    #[tokio::test]
    async fn dropped_run_stops_its_job_and_closes_its_run() {
        let dir = tempfile::tempdir().unwrap();
        let reg = Arc::new(fondation_providers::ProviderRegistry::default());
        let adapter = Arc::new(NativeBotAdapter::new());
        reg.register(adapter.clone());
        let rt = runtime_with_threads(dir.path(), reg, &[("thr_n", NATIVE_INSTANCE_ID)]);
        let host = Arc::new(RemoteNativeRunHost::new(&rt, adapter.clone()));
        let (seen_tx, seen_rx) = oneshot::channel::<()>();
        let task = {
            let host = host.clone();
            tokio::spawn(async move {
                host.run(
                    &native_bot("thr_n"),
                    "go",
                    CancellationToken::new(),
                    Box::new(move |_, _, token| {
                        async move {
                            token.cancelled().await;
                            let _ = seen_tx.send(());
                            TurnOutcome::Interrupted
                        }
                        .boxed()
                    }),
                )
                .await
            })
        };
        for _ in 0..200 {
            if adapter.slots.lock().running.contains_key("thr_n") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(adapter.slots.lock().running.contains_key("thr_n"));
        task.abort();
        let _ = task.await;
        tokio::time::timeout(Duration::from_secs(2), seen_rx)
            .await
            .expect("job cancelled")
            .unwrap();
        wait_cancelled(&rt, "thr_n").await;
    }

    /// Review T13 m2: a late drop of an older turn's guard leaves the thread's next run alone;
    /// the guard of the current run still cancels it (from `Starting`, straight to `Cancelled`).
    #[tokio::test]
    async fn late_drop_never_cancels_the_next_run() {
        let dir = tempfile::tempdir().unwrap();
        // No adapter under the native id: the run stays `Starting`.
        let reg = Arc::new(fondation_providers::ProviderRegistry::default());
        let rt = runtime_with_threads(dir.path(), reg, &[("thr_n", NATIVE_INSTANCE_ID)]);
        rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: "s_next".into(),
            command: OrchestrationCommand::SendTurn {
                thread_id: "thr_n".into(),
                run_id: "run_next".into(),
                text: "go".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
                model_options: None,
                sender: None,
            },
        })
        .unwrap();
        let cancel_requested = |rt: &FondationRuntime| match run_state(rt, "thr_n") {
            fondation_protocol::RunState::Starting {
                run_id,
                cancel_requested,
                ..
            } => {
                assert_eq!(run_id, "run_next");
                cancel_requested
            }
            other => panic!("{other:?}"),
        };
        assert!(!cancel_requested(&rt));
        let adapter = NativeBotAdapter::new();
        drop(OpenRun {
            rt: &rt,
            adapter: &adapter,
            thread_id: "thr_n",
            run_id: "run_old",
            armed: true,
        });
        assert!(!cancel_requested(&rt));
        drop(OpenRun {
            rt: &rt,
            adapter: &adapter,
            thread_id: "thr_n",
            run_id: "run_next",
            armed: true,
        });
        // The current run's guard ends it: a run still `Starting` is cancelled at once.
        assert!(matches!(
            run_state(&rt, "thr_n"),
            fondation_protocol::RunState::Cancelled { ref run_id } if run_id == "run_next"
        ));
    }

    /// What a provider adapter was handed: MCP servers, notes, primary MCP URL.
    #[derive(Default)]
    struct Recorder {
        id: String,
        seen: Mutex<Vec<(usize, usize, Option<String>)>>,
    }

    #[async_trait]
    impl ProviderAdapter for Recorder {
        fn instance_id(&self) -> &str {
            &self.id
        }
        fn label(&self) -> &str {
            "Recorder"
        }
        fn driver_kind(&self) -> &str {
            "recorder"
        }
        fn default_model(&self) -> Option<String> {
            None
        }
        fn models(&self) -> Vec<ModelDescriptor> {
            Vec::new()
        }
        fn capabilities(&self) -> ProviderCapabilities {
            NativeBotAdapter::new().capabilities()
        }
        async fn health_check(&self) -> (bool, Option<String>) {
            (true, None)
        }
        async fn run_turn(
            &self,
            req: TurnRequest,
            tx: mpsc::Sender<ProviderEvent>,
        ) -> Result<(), ProviderError> {
            self.seen.lock().push((
                req.session_mcp.servers.len(),
                req.session_mcp.notes.len(),
                req.mcp_endpoint_url.clone(),
            ));
            let _ = tx
                .send(ProviderEvent::TurnCompleted {
                    thread_id: req.thread_id,
                    run_id: req.run_id,
                })
                .await;
            Ok(())
        }
        async fn cancel_turn(&self, _thread_id: &str) -> Result<(), ProviderError> {
            Ok(())
        }
    }

    /// T12 m6 (Ruling T11): a native turn gets no MCP session and no primary MCP URL; another
    /// provider's turn on the same daemon still gets its primary URL.
    #[tokio::test]
    async fn native_turn_gets_no_mcp_session() {
        let dir = tempfile::tempdir().unwrap();
        let reg = Arc::new(fondation_providers::ProviderRegistry::default());
        let native = Arc::new(Recorder {
            id: NATIVE_INSTANCE_ID.into(),
            ..Recorder::default()
        });
        let other = Arc::new(Recorder {
            id: "other".into(),
            ..Recorder::default()
        });
        reg.register(native.clone());
        reg.register(other.clone());
        let rt = runtime_with_threads(
            dir.path(),
            reg,
            &[("thr_n", NATIVE_INSTANCE_ID), ("thr_o", "other")],
        );
        for thread_id in ["thr_n", "thr_o"] {
            rt.dispatch_bot_runtime(CommandEnvelope {
                idempotency_key: format!("s_{thread_id}"),
                command: OrchestrationCommand::SendTurn {
                    thread_id: thread_id.into(),
                    run_id: format!("run_{thread_id}"),
                    text: "go".into(),
                    attachments: vec![],
                    model_id: None,
                    provider_instance_id: None,
                    runtime_mode: None,
                    interaction_mode: None,
                    model_options: None,
                    sender: None,
                },
            })
            .unwrap();
        }
        for _ in 0..500 {
            if !native.seen.lock().is_empty() && !other.seen.lock().is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(native.seen.lock().as_slice(), [(0, 0, None)]);
        let seen = other.seen.lock();
        assert_eq!(seen.len(), 1);
        assert!(
            seen[0].2.as_deref().is_some_and(|u| u.ends_with("/mcp")),
            "{seen:?}"
        );
    }
}
