//! What the apps hold of the logic that talks to the daemon: one object per job, made from the
//! client and the device's store. The logic itself takes a [`DaemonCalls`] and is tested apart.
//!
//! `machine`: the address of the attached daemon, or its environment id; always the same text for
//! the same machine, since what waits on disk is kept under it.

use std::collections::HashMap;
use std::sync::Arc;

use super::approvals::child::{self, ChildRequest};
use super::approvals::outbox::{AnswerResult, ApprovalOutbox, NotificationAnswer};
use super::calls::{Answer, CallFuture, DaemonCalls};
use super::composer::send::{
    self, NewThread, NewThreadResult, OutgoingTurn, TargetThread, TurnSendResult,
};
use super::notices::app_center;
use super::notices::presence::{PresenceSync, PresenceUpdate};
use super::outbox::messages::{DirectSend, OutboxMessage, RejectedMessage, ThreadOutbox};
use super::settings::github_app::{GitHubApp, GitHubAppView};
use super::settings::kv_sync::{MachineKv, MachineValue};
use super::settings::server_settings::MachineSettingsFields;
use super::state::{DeviceState, StateError};
use crate::client::{ConnectionState, FondationClient};
use crate::transport::HttpTransport;

/// The daemon attached when a job starts. Once the client moves to another one, every call is
/// "no answer": the rest of the job must not reach the wrong machine.
pub(crate) struct Attached {
    client: Arc<FondationClient>,
    transport: Option<Arc<HttpTransport>>,
}

impl Attached {
    pub(crate) fn new(client: &Arc<FondationClient>) -> Self {
        Attached {
            client: Arc::clone(client),
            transport: client.attached().ok(),
        }
    }

    fn still_there(&self) -> bool {
        let now = self.client.attached().ok();
        matches!((&self.transport, now), (Some(a), Some(b)) if Arc::ptr_eq(a, &b))
    }

    fn online(&self) -> bool {
        self.still_there() && self.client.connection_state() == ConnectionState::Online
    }
}

impl DaemonCalls for Attached {
    fn call<'a>(
        &'a self,
        method: &'static str,
        path: String,
        body: Option<String>,
        timeout_ms: u64,
    ) -> CallFuture<'a> {
        if !self.still_there() {
            return Box::pin(std::future::ready(Answer::none()));
        }
        self.client.call(method, path, body, timeout_ms)
    }
}

/// Runs a job on the client's runtime. `None`: the client is closing.
pub(crate) async fn job<T, F, Fut>(client: &Arc<FondationClient>, work: F) -> Option<T>
where
    T: Send + 'static,
    F: FnOnce(Attached) -> Fut,
    Fut: Future<Output = T> + Send + 'static,
{
    let work = work(Attached::new(client));
    client.run(async move { Ok(work.await) }).await.ok()
}

fn closing() -> StateError {
    StateError::Storage {
        detail: "the app is closing".into(),
    }
}

/// The values of `/api/kv` (the machine settings of the registry), with a copy on the device.
#[derive(uniffi::Object)]
pub struct MachineValues {
    client: Arc<FondationClient>,
    kv: Arc<MachineKv>,
}

#[uniffi::export]
impl MachineValues {
    #[uniffi::constructor]
    pub fn new(client: Arc<FondationClient>, state: Arc<DeviceState>, machine: String) -> Self {
        let secrets = Arc::clone(&client.platform.secure_store);
        MachineValues {
            client,
            kv: Arc::new(MachineKv::new(state, secrets, &machine)),
        }
    }

    /// The last value seen, a write that waits included. JSON text.
    pub fn cached(&self, key: &str) -> Option<String> {
        self.kv.cached(key)
    }

    pub fn is_pending(&self, key: &str) -> bool {
        self.kv.is_pending(key)
    }

    pub async fn read(&self, key: String) -> MachineValue {
        let kv = Arc::clone(&self.kv);
        job(&self.client, |c| async move { kv.read(&c, &key).await })
            .await
            .unwrap_or(MachineValue::Failed)
    }

    /// Kept on the device at once, then sent. `false`: it goes again before the next read; or, when
    /// `is_pending` is false, the machine refused it and `cached` is its own value.
    pub async fn write(&self, key: String, json: String) -> Result<bool, StateError> {
        self.kv.write(&key, &json)?;
        let kv = Arc::clone(&self.kv);
        let sent = job(&self.client, |c| async move { kv.flush(&c, &key).await }).await;
        Ok(sent.unwrap_or(false))
    }

    /// Back to the default. `false`: the machine did not answer, the removal goes again.
    pub async fn remove(&self, key: String) -> Result<bool, StateError> {
        let kv = Arc::clone(&self.kv);
        job(&self.client, |c| async move { kv.remove(&c, &key).await })
            .await
            .unwrap_or_else(|| Err(closing()))
    }
}

/// `/api/settings` of the machine. Fields this version does not know are kept.
#[derive(uniffi::Object)]
pub struct MachineSettings {
    client: Arc<FondationClient>,
    fields: Arc<MachineSettingsFields>,
}

#[uniffi::export]
impl MachineSettings {
    #[uniffi::constructor]
    pub fn new(client: Arc<FondationClient>, state: Arc<DeviceState>, machine: String) -> Self {
        MachineSettings {
            client,
            fields: Arc::new(MachineSettingsFields::new(state, &machine)),
        }
    }

    /// What to show, as a JSON object; `None` until a machine answered once.
    pub fn current(&self) -> Option<String> {
        let fields = self.fields.current()?;
        Some(serde_json::Value::Object(fields).to_string())
    }

    /// `false`: the machine did not answer, what is shown stays.
    pub async fn load(&self) -> Result<bool, StateError> {
        let f = Arc::clone(&self.fields);
        job(&self.client, |c| async move { f.load(&c).await })
            .await
            .unwrap_or_else(|| Err(closing()))
    }

    /// Changes one field and sends it. `false`: the change waits on the device and goes with the
    /// next `load`, or the machine refused it: `current` then has its own value.
    pub async fn set(&self, field: String, value_json: String) -> Result<bool, StateError> {
        let Ok(value) = serde_json::from_str(&value_json) else {
            return Err(StateError::InvalidValue { key: field });
        };
        if !self.fields.set(&field, value)? {
            return Ok(false);
        }
        let f = Arc::clone(&self.fields);
        let sent = job(&self.client, |c| async move { f.save(&c).await }).await;
        Ok(sent.unwrap_or(false))
    }
}

/// The GitHub App row of the settings. Read `view` after each call. When `load` or `sign_in` is
/// true, a sign-in is under way: run `wait`.
#[derive(uniffi::Object)]
pub struct GitHubAppModel {
    client: Arc<FondationClient>,
    app: Arc<GitHubApp>,
}

#[uniffi::export]
impl GitHubAppModel {
    #[uniffi::constructor]
    pub fn new(client: Arc<FondationClient>) -> Self {
        GitHubAppModel {
            client,
            app: Arc::default(),
        }
    }

    pub fn view(&self) -> GitHubAppView {
        self.app.view()
    }

    pub fn dismiss_alert(&self) {
        self.app.dismiss_alert();
    }

    pub async fn load(&self) -> bool {
        let app = Arc::clone(&self.app);
        let r = job(&self.client, |c| async move { app.load(&c).await }).await;
        r.unwrap_or(false)
    }

    pub async fn guide(&self) -> Option<String> {
        let app = Arc::clone(&self.app);
        job(&self.client, |c| async move { app.guide(&c).await }).await?
    }

    pub async fn sign_in(&self) -> bool {
        let app = Arc::clone(&self.app);
        let r = job(&self.client, |c| async move { app.sign_in(&c).await }).await;
        r.unwrap_or(false)
    }

    pub async fn wait(&self) {
        let app = Arc::clone(&self.app);
        job(&self.client, |c| async move { app.wait(&c).await }).await;
    }

    pub async fn cancel(&self) {
        let app = Arc::clone(&self.app);
        job(&self.client, |c| async move { app.cancel(&c).await }).await;
    }

    pub async fn sign_out(&self) {
        let app = Arc::clone(&self.app);
        job(&self.client, |c| async move { app.sign_out(&c).await }).await;
    }

    /// The error to show; `None` when saved.
    pub async fn save_config(
        &self,
        client_id: String,
        slug: String,
        app_name: String,
    ) -> Option<String> {
        let app = Arc::clone(&self.app);
        job(&self.client, |c| async move {
            app.save_config(&c, &client_id, &slug, &app_name).await
        })
        .await?
    }
}

/// The messages that wait for the machine. One for the app, whatever the machine.
#[derive(uniffi::Object)]
pub struct MessageOutbox {
    client: Arc<FondationClient>,
    outbox: Arc<ThreadOutbox>,
}

#[uniffi::export]
impl MessageOutbox {
    #[uniffi::constructor]
    pub fn new(client: Arc<FondationClient>, state: Arc<DeviceState>) -> Result<Self, StateError> {
        Ok(MessageOutbox {
            client,
            outbox: Arc::new(ThreadOutbox::open(state)?),
        })
    }

    /// The bubbles of a thread, oldest first.
    pub fn messages(&self, thread_id: &str, now_ms: i64) -> Vec<OutboxMessage> {
        self.outbox.messages(thread_id, now_ms)
    }

    /// The thread has messages that wait: the next one must join the queue, to keep the order.
    pub fn holds(&self, thread_id: &str) -> bool {
        self.outbox.holds(thread_id)
    }

    pub fn has_queued(&self, machine: &str) -> bool {
        self.outbox.has_queued(machine)
    }

    /// Queues without trying. Answers the id of the message.
    pub fn enqueue(&self, machine: &str, turn: OutgoingTurn) -> Result<String, StateError> {
        self.outbox.enqueue(machine, turn)
    }

    /// Edit or delete: takes the message out. `None`: it is on its way or gone.
    pub fn take(&self, id: &str) -> Result<Option<OutgoingTurn>, StateError> {
        self.outbox.take(id)
    }

    /// Texts the machine refused while they waited, for the composer of the thread.
    pub fn take_rejected(&self, thread_id: &str) -> Result<Vec<RejectedMessage>, StateError> {
        self.outbox.take_rejected(thread_id)
    }

    /// Sends now, and queues when the machine does not answer.
    pub async fn send(
        &self,
        machine: String,
        turn: OutgoingTurn,
        target: Option<TargetThread>,
    ) -> Result<DirectSend, StateError> {
        let o = Arc::clone(&self.outbox);
        job(&self.client, |c| async move {
            o.send(&c, &machine, turn, target).await
        })
        .await
        .unwrap_or_else(|| Err(closing()))
    }

    /// "Try again" on one message. `None`: it is on its way or gone.
    pub async fn retry(
        &self,
        machine: String,
        id: String,
        target: Option<TargetThread>,
    ) -> Option<DirectSend> {
        let o = Arc::clone(&self.outbox);
        job(&self.client, |c| async move {
            o.retry(&c, &machine, &id, &|_| target.clone()).await
        })
        .await?
    }

    /// Sends what waits, in order, while the connection is up. Call it when the connection comes
    /// back, then every 5 s while `has_queued`. `threads`: the ones the app knows, by id.
    pub async fn flush(&self, machine: String, threads: HashMap<String, TargetThread>) {
        let o = Arc::clone(&self.outbox);
        job(&self.client, |c| async move {
            let find = |id: &str| threads.get(id).cloned();
            o.flush(&c, &machine, &|| c.online(), &find).await;
        })
        .await;
    }
}

/// Answers given from a notification. One for the app.
#[derive(uniffi::Object)]
pub struct ApprovalAnswers {
    client: Arc<FondationClient>,
    outbox: Arc<ApprovalOutbox>,
}

#[uniffi::export]
impl ApprovalAnswers {
    #[uniffi::constructor]
    pub fn new(client: Arc<FondationClient>, state: Arc<DeviceState>) -> Self {
        ApprovalAnswers {
            client,
            outbox: Arc::new(ApprovalOutbox::new(state)),
        }
    }

    pub fn is_empty(&self) -> bool {
        self.outbox.is_empty()
    }

    pub fn next_attempt_at_ms(&self) -> Option<i64> {
        self.outbox.next_attempt_at_ms()
    }

    /// The answer is kept on the device before the first try. `None`: nothing to post, a `flush`
    /// meanwhile has the result.
    pub async fn answer(
        &self,
        machine: String,
        answer: NotificationAnswer,
    ) -> Result<Option<AnswerResult>, StateError> {
        let o = Arc::clone(&self.outbox);
        job(&self.client, |c| async move {
            o.answer(&c, &machine, answer).await
        })
        .await
        .unwrap_or_else(|| Err(closing()))
    }

    /// Sends the answers that wait. `all_due`: the connection is back, do not wait for the next
    /// try of each.
    pub async fn flush(&self, machine: String, all_due: bool) -> Vec<AnswerResult> {
        let o = Arc::clone(&self.outbox);
        job(&self.client, |c| async move {
            o.flush(&c, &machine, all_due).await
        })
        .await
        .unwrap_or_default()
    }
}

/// Presence of this device for the notices of one machine. A `None` answer changes nothing.
#[derive(uniffi::Object)]
pub struct NoticePresence {
    client: Arc<FondationClient>,
    sync: Arc<PresenceSync>,
}

#[uniffi::export]
impl NoticePresence {
    /// `platform`: `android` or `windows`.
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        state: Arc<DeviceState>,
        platform: String,
    ) -> Result<Self, StateError> {
        Ok(NoticePresence {
            client,
            sync: Arc::new(PresenceSync::new(&state, &platform)?),
        })
    }

    /// Call on each change, and every 30 s with `heartbeat`.
    pub async fn report(
        &self,
        active: bool,
        viewing_thread_id: Option<String>,
        heartbeat: bool,
        now_ms: i64,
    ) -> Option<PresenceUpdate> {
        let s = Arc::clone(&self.sync);
        job(&self.client, |c| async move {
            s.report(&c, active, viewing_thread_id, heartbeat, now_ms)
                .await
        })
        .await?
    }

    /// Before a notice is submitted.
    pub async fn refresh_if_stale(&self, now_ms: i64) -> Option<PresenceUpdate> {
        let s = Arc::clone(&self.sync);
        job(&self.client, |c| async move {
            s.refresh_if_stale(&c, now_ms).await
        })
        .await?
    }

    /// For `NoticeEffects::tell_read`.
    pub async fn tell_read(&self, thread_id: String) {
        let s = Arc::clone(&self.sync);
        job(&self.client, |c| async move {
            s.tell_read(&c, &thread_id).await
        })
        .await;
    }
}

#[uniffi::export]
impl FondationClient {
    /// Sends a message as the composer does: started, steered or queued, with the options of the
    /// turn. `MessageOutbox::send` does the same and queues when the machine does not answer.
    pub async fn send_turn(
        self: Arc<Self>,
        turn: OutgoingTurn,
        target: Option<TargetThread>,
    ) -> TurnSendResult {
        job(
            &self,
            |c| async move { send::send_turn(&c, turn, target).await },
        )
        .await
        .unwrap_or_else(|| TurnSendResult {
            failure: Some("The app is closing.".into()),
            ..Default::default()
        })
    }

    /// `create_thread` with every choice of the new thread screen. `None`: the app is closing.
    pub async fn create_thread_with(self: Arc<Self>, new: NewThread) -> Option<NewThreadResult> {
        job(&self, |c| async move { send::create_thread(&c, new).await }).await
    }

    /// What the sub-agents of a thread ask for. `None`: keep the list shown.
    pub async fn child_requests_of(
        self: Arc<Self>,
        parent_thread_id: String,
    ) -> Option<Vec<ChildRequest>> {
        job(&self, |c| async move {
            child::read_child_requests(&c, &parent_thread_id).await
        })
        .await?
    }

    /// Answers a device that wants to connect to this machine: `approve` or `deny`.
    pub async fn decide_pair_request(self: Arc<Self>, request_id: String, action: String) -> bool {
        let r = job(&self, |c| async move {
            app_center::decide_pair(&c, &request_id, &action).await
        });
        r.await.unwrap_or(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::lock;
    use crate::{ClientEvent, ClientObserver, LogLevel, Logger, SecureStore};

    struct Nothing;
    impl SecureStore for Nothing {
        fn get(&self, _: String) -> Option<String> {
            None
        }
        fn set(&self, _: String, _: String) {}
        fn remove(&self, _: String) {}
    }
    impl ClientObserver for Nothing {
        fn on_event(&self, _: ClientEvent) {}
    }
    impl Logger for Nothing {
        fn log(&self, _: LogLevel, _: String) {}
    }

    #[test]
    fn a_job_ends_when_the_client_moves_to_another_daemon() {
        let dir = tempfile::tempdir().unwrap();
        let client = FondationClient::new(
            dir.path().to_string_lossy().into_owned(),
            Arc::new(Nothing),
            Arc::new(Nothing),
            Arc::new(Nothing),
        )
        .unwrap();
        assert!(!Attached::new(&client).still_there());
        let go = |url: &str| {
            *lock(&client.transport) = Some(Arc::new(HttpTransport::new(url, None).unwrap()));
        };
        go("http://127.0.0.1:1");
        let job = Attached::new(&client);
        assert!(job.still_there() && !job.online());
        go("http://127.0.0.1:2");
        assert!(!job.still_there());
        assert!(Attached::new(&client).still_there());
    }
}
