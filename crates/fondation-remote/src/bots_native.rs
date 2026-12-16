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

use std::collections::HashMap;
use std::sync::{Arc, Weak};
use std::time::Duration;

use async_trait::async_trait;
use axum::Router;
use axum::body::Bytes;
use axum::extract::{Path as AxPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, put};
use fondation_bots::engine_native::{NativeJob, NativeRunHost, SecretVault};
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

/// Provider instance (and driver kind) of the native bot turns.
pub const NATIVE_INSTANCE_ID: &str = "fondation-native";
const NATIVE_LABEL: &str = "Fondation native";
/// `TurnFailed` code of a native run that has no staged job (the turn did not come from the
/// native engine).
pub const NATIVE_JOB_MISSING: &str = "native_job_missing";
/// `TurnFailed` code of a native turn whose engine failed; the message is the engine's error.
pub const NATIVE_ENGINE_FAILED: &str = "native_engine";
/// Error of a native turn whose staged job was dropped before it ran.
pub const NATIVE_TURN_LOST: &str = "native_turn_lost";
const DAEMON_GONE: &str = "daemon_unavailable";
/// Reason of the `CancelRun` the run host sends when the bot's turn is stopped.
pub const STOP_REASON: &str = "bot_stopped";
/// How long a stopped turn may take to hand its outcome back.
const STOP_GRACE: Duration = Duration::from_secs(5);
/// Prefix of the idempotency key of the engine's own `SendTurn` (`bots_glue` P1 marker).
const BOT_TURN_KEY_PREFIX: &str = "bot_turn_";

/// A job waiting for its run: the run id it was sent with, the job and where its outcome goes.
struct Staged {
    run_id: String,
    job: NativeJob,
    done: oneshot::Sender<TurnOutcome>,
}

#[derive(Default)]
struct Slots {
    /// Jobs staged by the run host, by home thread, until the orchestrator starts their run.
    pending: HashMap<String, Staged>,
    /// Cancel token of each running job, by home thread.
    running: HashMap<String, CancellationToken>,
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

    /// Stops the thread's turn: cancels its running job, or ends a staged one as `Interrupted`.
    fn stop(&self, thread_id: &str) {
        let staged = {
            let mut slots = self.slots.lock();
            if let Some(token) = slots.running.get(thread_id) {
                token.cancel();
                None
            } else {
                slots.pending.remove(thread_id)
            }
        };
        if let Some(s) = staged {
            let _ = s.done.send(TurnOutcome::Interrupted);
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
        events_tx: mpsc::UnboundedSender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let TurnRequest {
            thread_id, run_id, ..
        } = req;
        let token = CancellationToken::new();
        let staged = {
            let mut slots = self.slots.lock();
            match slots.pending.remove(&thread_id) {
                Some(s) if s.run_id == run_id => {
                    slots.running.insert(thread_id.clone(), token.clone());
                    Some(s)
                }
                // Another run's job stays staged for its own run.
                Some(other) => {
                    slots.pending.insert(thread_id.clone(), other);
                    None
                }
                None => None,
            }
        };
        let Some(Staged { job, done, .. }) = staged else {
            tracing::warn!("bot_native_job_missing");
            let _ = events_tx.send(ProviderEvent::TurnFailed {
                thread_id,
                run_id,
                code: NATIVE_JOB_MISSING.into(),
                message: "No native bot turn is waiting for this run.".into(),
                detail: None,
            });
            return Ok(());
        };
        let _ = events_tx.send(ProviderEvent::TurnStarted {
            thread_id: thread_id.clone(),
            run_id: run_id.clone(),
        });
        let outcome = job(run_id.clone(), events_tx.clone(), token.child_token()).await;
        self.slots.lock().running.remove(&thread_id);
        match &outcome {
            // The supervisor posts the limit's report itself (`limit_report`) once the turn
            // is back: the run only ends here.
            TurnOutcome::Done { .. } | TurnOutcome::LimitReached(_) => {
                let _ = events_tx.send(ProviderEvent::TurnCompleted {
                    thread_id: thread_id.clone(),
                    run_id: run_id.clone(),
                });
            }
            TurnOutcome::Failed { error } => {
                let _ = events_tx.send(ProviderEvent::TurnFailed {
                    thread_id: thread_id.clone(),
                    run_id: run_id.clone(),
                    code: NATIVE_ENGINE_FAILED.into(),
                    message: error.clone(),
                    detail: None,
                });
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
}

impl RemoteNativeRunHost {
    pub fn new(rt: &Arc<FondationRuntime>, adapter: Arc<NativeBotAdapter>) -> Self {
        Self {
            rt: Arc::downgrade(rt),
            adapter,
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
        self.adapter.stage(
            &thread_id,
            Staged {
                run_id: run_id.clone(),
                job,
                done,
            },
        );
        let sent = rt.dispatch_bot_runtime(CommandEnvelope {
            idempotency_key: format!("{BOT_TURN_KEY_PREFIX}{}", uuid::Uuid::now_v7().simple()),
            command: OrchestrationCommand::SendTurn {
                thread_id: thread_id.clone(),
                run_id,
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
        if let Err(error) = sent {
            self.adapter.unstage(&thread_id);
            tracing::warn!(bot_id = %bot.id, "bot_native_send_turn_failed");
            return TurnOutcome::Failed { error };
        }
        let outcome = tokio::select! {
            got = &mut outcome_rx => {
                let got: Result<TurnOutcome, oneshot::error::RecvError> = got;
                got.unwrap_or_else(|_| TurnOutcome::Failed {
                    error: NATIVE_TURN_LOST.into(),
                })
            }
            () = cancel.cancelled() => {
                self.adapter.stop(&thread_id);
                Self::cancel_run(&rt, &thread_id);
                if tokio::time::timeout(STOP_GRACE, outcome_rx).await.is_err() {
                    tracing::warn!(bot_id = %bot.id, "bot_native_stop_slow");
                }
                return TurnOutcome::Interrupted;
            }
        };
        // A run the loop ended on its own stop (turn token) is still open: close it. After a
        // client's stop the run is already cancelled and this changes nothing.
        if matches!(outcome, TurnOutcome::Interrupted) {
            Self::cancel_run(&rt, &thread_id);
        }
        outcome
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

fn error(status: StatusCode, msg: &str) -> Response {
    (status, axum::Json(json!({ "error": msg }))).into_response()
}

const UNKNOWN_VENDOR: &str = "Unknown vendor";
const NO_VAULT: &str = "The vault is not ready yet";
const BAD_KEY_BODY: &str = "The body must be {\"key\": \"...\"}";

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
    AxPath(vendor): AxPath<String>,
    body: Bytes,
) -> Response {
    let Some(vendor) = NativeVendor::from_slug(&vendor) else {
        return error(StatusCode::NOT_FOUND, UNKNOWN_VENDOR);
    };
    let key = match serde_json::from_slice::<serde_json::Value>(&body) {
        Ok(serde_json::Value::Object(mut m)) => match m.remove("key") {
            Some(serde_json::Value::String(k)) => k,
            _ => return error(StatusCode::BAD_REQUEST, BAD_KEY_BODY),
        },
        _ => return error(StatusCode::BAD_REQUEST, BAD_KEY_BODY),
    };
    let Some(hub) = device_connectors::installed() else {
        return error(StatusCode::SERVICE_UNAVAILABLE, NO_VAULT);
    };
    let description = format!("Bot API key ({})", vendor.label());
    // `vault_put` messages name the rule broken, never the value.
    match hub.vault_put(vendor.vault_name(), key.trim(), &description) {
        Ok(()) => {
            tracing::info!(vendor = vendor.slug(), "bot_native_key_saved");
            StatusCode::NO_CONTENT.into_response()
        }
        Err(e) => {
            tracing::warn!(vendor = vendor.slug(), "bot_native_key_refused");
            error(StatusCode::BAD_REQUEST, &e)
        }
    }
}

/// `DELETE /api/bots/native/keys/{vendor}`: removes the vendor's fixed entry.
async fn delete_key(
    State(_rt): State<Arc<FondationRuntime>>,
    AxPath(vendor): AxPath<String>,
) -> Response {
    let Some(vendor) = NativeVendor::from_slug(&vendor) else {
        return error(StatusCode::NOT_FOUND, UNKNOWN_VENDOR);
    };
    let Some(hub) = device_connectors::installed() else {
        return error(StatusCode::SERVICE_UNAVAILABLE, NO_VAULT);
    };
    match hub.vault_delete(vendor.vault_name()) {
        Ok(_) => {
            tracing::info!(vendor = vendor.slug(), "bot_native_key_deleted");
            StatusCode::NO_CONTENT.into_response()
        }
        Err(e) => {
            tracing::warn!(vendor = vendor.slug(), error = %e, "bot_native_key_delete_failed");
            error(StatusCode::INTERNAL_SERVER_ERROR, &e)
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
            model_options: None,
            env: vec![],
            lost_session_replay: None,
        }
    }

    fn staged(run_id: &str, job: NativeJob) -> (Staged, oneshot::Receiver<TurnOutcome>) {
        let (done, rx) = oneshot::channel();
        (
            Staged {
                run_id: run_id.into(),
                job,
                done,
            },
            rx,
        )
    }

    fn drain(rx: &mut mpsc::UnboundedReceiver<ProviderEvent>) -> Vec<ProviderEvent> {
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
            let (tx, mut rx) = mpsc::unbounded_channel();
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
        let (tx, mut rx) = mpsc::unbounded_channel();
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
        let (tx, _rx) = mpsc::unbounded_channel();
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
}
