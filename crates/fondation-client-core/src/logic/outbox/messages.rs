//! The message outbox (APPLOGIC-001, `MobileThreadB1Outbox.swift`): every message sent into a
//! thread goes through it, so each bubble has one visible state, and a message the machine did
//! not take survives a quit.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::send_state::{
    MessageSendOutcome, MessageSendState, QueueOutcome, message_footnote, message_send_outcome,
    queue_outcome,
};
use crate::cache::now_ms;
use crate::logic::calls::DaemonCalls;
use crate::logic::composer::send::{OutgoingTurn, TargetThread, Try, TurnSendResult, send_turn_as};
use crate::logic::composer::{TurnAttachment, new_key, new_run_id};
use crate::logic::failures::GENERIC;
use crate::logic::models::routing::TurnOptions;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

const BUCKET: &str = "threadOutbox";
const REJECTED: &str = "threadOutboxRejected";
/// Wait between two tries while messages wait.
pub const RETRY_EVERY: Duration = Duration::from_secs(5);

/// A message of the outbox, with the field names the phone app saves.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    id: String,
    thread_id: String,
    text: String,
    created_at_ms: i64,
    provider: Option<String>,
    model: Option<String>,
    runtime_mode: Option<String>,
    run_id: Option<String>,
    idempotency_key: Option<String>,
    /// Absent: queued.
    state: Option<MessageSendState>,
    failure: Option<String>,
    attachments: Option<Vec<TurnAttachment>>,
    effort: Option<String>,
    thinking: Option<bool>,
    fast_mode: Option<bool>,
    agent: Option<String>,
    selects: Option<HashMap<String, String>>,
    #[serde(default)]
    follow_up: Option<String>,
    /// The machine of the thread: another one never gets the message. Absent: any.
    machine: Option<String>,
    /// Order of the messages, whatever the clock does. 0 in what the phone app saved.
    #[serde(default)]
    seq: u64,
}

impl Entry {
    fn send_state(&self) -> MessageSendState {
        self.state.unwrap_or(MessageSendState::Queued)
    }

    fn files(&self) -> &[TurnAttachment] {
        self.attachments.as_deref().unwrap_or_default()
    }

    /// After a send that did not end. Files are not sent again by themselves.
    fn state_after_a_cut(&self) -> MessageSendState {
        if self.files().is_empty() {
            MessageSendState::Queued
        } else {
            MessageSendState::Failed
        }
    }

    fn is_for(&self, machine: &str) -> bool {
        self.machine.as_deref().is_none_or(|m| m == machine)
    }

    fn turn(&self) -> OutgoingTurn {
        OutgoingTurn {
            thread_id: self.thread_id.clone(),
            text: self.text.clone(),
            attachments: self.files().to_vec(),
            provider: self.provider.clone(),
            model: self.model.clone(),
            runtime_mode: Some(self.runtime_mode.clone().unwrap_or_else(|| "auto".into())),
            interaction_mode: None,
            options: TurnOptions {
                effort: self.effort.clone(),
                thinking: self.thinking,
                fast_mode: self.fast_mode,
                agent: self.agent.clone(),
                selects: self.selects.clone(),
            },
            run_id: self.run_id.clone(),
            idempotency_key: self.idempotency_key.clone(),
            follow_up: self.follow_up.clone(),
        }
    }
}

/// A message of this device as its bubble shows it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct OutboxMessage {
    pub id: String,
    pub created_at_ms: i64,
    pub state: MessageSendState,
    /// Foot of the bubble; `None` during the first 600 ms of a send.
    pub footnote: Option<String>,
    /// Why the last try failed, for the menu of the bubble and the screen reader.
    pub failure: Option<String>,
    /// The message itself: "Edit" puts it back in the composer.
    pub turn: OutgoingTurn,
}

/// A text the machine refused: it goes back to the composer of its thread.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct RejectedMessage {
    pub text: String,
    pub reason: String,
    /// The whole message, with its files, its model and its options. `None`: an older version of
    /// the app kept the text only.
    #[uniffi(default = None)]
    pub turn: Option<OutgoingTurn>,
}

/// A refused message on the disk.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Rejected {
    text: String,
    reason: String,
    #[serde(default)]
    message: Option<Entry>,
}

/// The end of a direct send.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DirectSend {
    pub outcome: MessageSendOutcome,
    /// `Refuse`: the caller gives the text back and shows `result.failure`.
    pub result: TurnSendResult,
}

#[derive(Default)]
struct Live {
    /// When each direct send started.
    sending_since: HashMap<String, i64>,
    /// The queued message on its way: its row says `Sending…`.
    flushing: Option<String>,
    is_flushing: bool,
}

/// Finds the thread a message goes to, for the steer or queue rule.
pub type FindThread<'a> = &'a (dyn Fn(&str) -> Option<TargetThread> + Send + Sync);

/// The outbox of the device. One for the app.
pub struct ThreadOutbox {
    state: Arc<DeviceState>,
    live: Mutex<Live>,
}

impl ThreadOutbox {
    /// Takes back what the last run left. A send cut by the end of the app is queued again (the
    /// same ids: it runs once); with files it waits for Retry.
    pub fn open(state: Arc<DeviceState>) -> Result<Self, StateError> {
        let outbox = ThreadOutbox {
            state,
            live: Mutex::default(),
        };
        for mut m in outbox.entries() {
            if m.send_state() == MessageSendState::Sending {
                m.state = Some(m.state_after_a_cut());
                outbox.save(&m)?;
            }
        }
        Ok(outbox)
    }

    fn live(&self) -> MutexGuard<'_, Live> {
        self.live.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Oldest first.
    fn entries(&self) -> Vec<Entry> {
        let mut all: Vec<Entry> = self
            .state
            .all(BUCKET)
            .into_values()
            .filter_map(|v| serde_json::from_value(v).ok())
            .collect();
        all.sort_by_key(|m| (m.seq, m.created_at_ms));
        all
    }

    fn entry(&self, id: &str) -> Option<Entry> {
        serde_json::from_value(self.state.get(BUCKET, id)?).ok()
    }

    fn save(&self, m: &Entry) -> Result<(), StateError> {
        self.state.put(BUCKET, &m.id, serde_json::json!(m))
    }

    /// Changes a message that is still there. A disk that refuses is logged: the message is on
    /// its way, or shows its state from memory at the next change.
    fn update(&self, id: &str, change: impl FnOnce(&mut Entry)) {
        if let Some(mut m) = self.entry(id) {
            change(&mut m);
            if let Err(e) = self.save(&m) {
                tracing::error!("outbox: {e}");
            }
        }
    }

    fn remove(&self, id: &str) {
        if let Err(e) = self.state.delete(BUCKET, id) {
            tracing::error!("outbox: {e}");
        }
    }

    /// A message without a word nor a file would hold the queue for ever.
    fn refuse_blank(turn: &OutgoingTurn) -> Result<(), StateError> {
        if swift::trim(&turn.text).is_empty() && turn.attachments.is_empty() {
            return Err(StateError::InvalidValue {
                key: "message".into(),
            });
        }
        Ok(())
    }

    fn new_entry(&self, machine: &str, turn: OutgoingTurn, state: MessageSendState) -> Entry {
        let id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let seq = self.entries().last().map_or(1, |m| m.seq + 1);
        Entry {
            // 12 characters of a UUID, its dash included, as in Swift.
            id: format!("msg_{}", &id[..12]),
            thread_id: turn.thread_id,
            text: turn.text,
            created_at_ms: now_ms(),
            provider: turn.provider,
            model: turn.model,
            runtime_mode: turn.runtime_mode,
            run_id: Some(turn.run_id.unwrap_or_else(new_run_id)),
            idempotency_key: Some(turn.idempotency_key.unwrap_or_else(new_key)),
            state: Some(state),
            failure: None,
            attachments: Some(turn.attachments).filter(|a| !a.is_empty()),
            effort: turn.options.effort,
            thinking: turn.options.thinking,
            fast_mode: turn.options.fast_mode,
            agent: turn.options.agent,
            selects: turn.options.selects,
            follow_up: turn.follow_up,
            machine: Some(machine.into()),
            seq,
        }
    }

    /// The messages of a thread that wait, go or failed, oldest first.
    pub fn messages(&self, thread_id: &str, now_ms: i64) -> Vec<OutboxMessage> {
        let live = self.live();
        self.entries()
            .into_iter()
            .filter(|m| m.thread_id == thread_id)
            .map(|m| {
                let queue_sends = live.flushing.as_ref() == Some(&m.id);
                let since = live.sending_since.get(&m.id).copied();
                OutboxMessage {
                    footnote: if queue_sends {
                        Some("Sending…".into())
                    } else {
                        message_footnote(m.send_state(), since, now_ms)
                    },
                    state: m.send_state(),
                    turn: m.turn(),
                    created_at_ms: m.created_at_ms,
                    failure: m.failure,
                    id: m.id,
                }
            })
            .collect()
    }

    /// While a thread holds a message here, it cannot move to another machine: "A message is
    /// still waiting to send from this device. Send or discard it first."
    pub fn holds(&self, thread_id: &str) -> bool {
        self.entries().iter().any(|m| m.thread_id == thread_id)
    }

    /// A message waits for this machine: run `flush` every `RETRY_EVERY`.
    pub fn has_queued(&self, machine: &str) -> bool {
        self.entries()
            .iter()
            .any(|m| m.send_state() == MessageSendState::Queued && m.is_for(machine))
    }

    /// Keeps a message for later. An error: it is not saved, the text stays in the composer.
    pub fn enqueue(&self, machine: &str, turn: OutgoingTurn) -> Result<String, StateError> {
        Self::refuse_blank(&turn)?;
        let m = self.new_entry(machine, turn, MessageSendState::Queued);
        self.save(&m)?;
        Ok(m.id)
    }

    /// "Edit" and "Delete": the message leaves the outbox. `None`: it is gone, or on its way: the
    /// machine may have it already.
    pub fn take(&self, id: &str) -> Result<Option<OutgoingTurn>, StateError> {
        // Held to the end: a flush reads and marks its message under the same lock.
        let live = self.live();
        let on_its_way = live.flushing.as_deref() == Some(id);
        let Some(m) = self
            .entry(id)
            .filter(|m| !on_its_way && m.send_state() != MessageSendState::Sending)
        else {
            return Ok(None);
        };
        self.state.delete(BUCKET, id)?;
        Ok(Some(m.turn()))
    }

    /// Sends a message now; its bubble shows its state until the machine takes it.
    pub async fn send(
        &self,
        calls: &dyn DaemonCalls,
        machine: &str,
        turn: OutgoingTurn,
        target: Option<TargetThread>,
    ) -> Result<DirectSend, StateError> {
        Self::refuse_blank(&turn)?;
        // Ids given by the caller: an earlier try, whose answer was lost.
        let how = if turn.idempotency_key.is_some() {
            Try::Again
        } else {
            Try::First
        };
        let m = self.new_entry(machine, turn, MessageSendState::Sending);
        self.save(&m)?;
        Ok(self.perform(calls, m, target, how).await)
    }

    /// "Retry" on a failed bubble: the same ids, options and files. `None`: the message is gone,
    /// is not failed, or belongs to another machine.
    pub async fn retry(
        &self,
        calls: &dyn DaemonCalls,
        machine: &str,
        id: &str,
        find: FindThread<'_>,
    ) -> Option<DirectSend> {
        let m = {
            // Held over the change of state: a double tap sends once.
            let _live = self.live();
            let m = self
                .entry(id)
                .filter(|m| m.send_state() == MessageSendState::Failed && m.is_for(machine))?;
            self.update(id, |m| m.state = Some(MessageSendState::Sending));
            m
        };
        let target = find(&m.thread_id);
        Some(self.perform(calls, m, target, Try::Again).await)
    }

    /// The key of a message follows its route, on the disk before the request leaves.
    fn set_key(&self, id: &str, key: &str) {
        self.update(id, |m| m.idempotency_key = Some(key.into()));
    }

    async fn perform(
        &self,
        calls: &dyn DaemonCalls,
        m: Entry,
        target: Option<TargetThread>,
        how: Try,
    ) -> DirectSend {
        self.update(&m.id, |m| {
            m.state = Some(MessageSendState::Sending);
            m.failure = None;
        });
        self.live().sending_since.insert(m.id.clone(), now_ms());
        // The caller may drop the send half way (a screen that closes): the message then waits
        // like one whose answer was lost, and is not "Sending" for ever.
        struct Cut<'a>(&'a ThreadOutbox, Option<&'a str>);
        impl Drop for Cut<'_> {
            fn drop(&mut self) {
                if let Some(id) = self.1 {
                    self.0.live().sending_since.remove(id);
                    self.0.update(id, |m| m.state = Some(m.state_after_a_cut()));
                }
            }
        }
        let mut cut = Cut(self, Some(&m.id));
        let new_key = |key: &str| self.set_key(&m.id, key);
        let result = send_turn_as(calls, m.turn(), target, how, &new_key).await;
        cut.1 = None;
        drop(cut);
        self.live().sending_since.remove(&m.id);
        let outcome = message_send_outcome(result.status, !m.files().is_empty());
        match outcome.next_state() {
            Some(next) => self.update(&m.id, |m| {
                m.state = Some(next);
                m.failure = result
                    .failure
                    .clone()
                    .filter(|_| next == MessageSendState::Failed);
            }),
            None => self.remove(&m.id),
        }
        DirectSend { outcome, result }
    }

    /// Sends the queued messages of a machine, oldest first, one flush at a time. Stops at the
    /// first one the machine cannot take now, which keeps the order. Call it while connected.
    pub async fn flush(
        &self,
        calls: &dyn DaemonCalls,
        machine: &str,
        connected: &(dyn Fn() -> bool + Send + Sync),
        find: FindThread<'_>,
    ) {
        if !connected() || std::mem::replace(&mut self.live().is_flushing, true) {
            return;
        }
        // Ends the flush even when the caller drops it half way.
        struct End<'a>(&'a ThreadOutbox);
        impl Drop for End<'_> {
            fn drop(&mut self) {
                let mut live = self.0.live();
                live.is_flushing = false;
                live.flushing = None;
            }
        }
        let _end = End(self);
        let queued = |m: &Entry| m.send_state() == MessageSendState::Queued && m.is_for(machine);
        for m in self.entries().into_iter().filter(queued) {
            if !connected() {
                return;
            }
            let m = {
                // Read and marked under one lock: "Edit" takes it before, or not at all.
                let mut live = self.live();
                // Taken back or sent another way meanwhile.
                let Some(m) = self.entry(&m.id).filter(queued) else {
                    continue;
                };
                live.flushing = Some(m.id.clone());
                m
            };
            // One an older version of the app let in: there is nothing to send.
            if Self::refuse_blank(&m.turn()).is_err() {
                self.remove(&m.id);
                continue;
            }
            // Always `Again`: the machine may have it, or the message before it started a run.
            let new_key = |key: &str| self.set_key(&m.id, key);
            let target = find(&m.thread_id);
            let result = send_turn_as(calls, m.turn(), target, Try::Again, &new_key).await;
            match queue_outcome(result.status) {
                QueueOutcome::RetryLater => return,
                QueueOutcome::Refused => {
                    // Not kept for the composer: it must not leave the outbox either.
                    if let Err(e) = self.reject(&m, result.failure) {
                        tracing::error!("outbox: {e}");
                        return;
                    }
                }
                QueueOutcome::Sent => {}
            }
            self.remove(&m.id);
            self.live().flushing = None;
        }
    }

    /// Kept on disk until the composer of the thread takes it.
    fn reject(&self, m: &Entry, reason: Option<String>) -> Result<(), StateError> {
        let mut rows = self.rejected(&m.thread_id);
        rows.push(serde_json::json!(Rejected {
            text: m.text.clone(),
            reason: reason.unwrap_or_else(|| GENERIC.into()),
            message: Some(m.clone()),
        }));
        self.state.put(REJECTED, &m.thread_id, Value::Array(rows))
    }

    /// As they are on the disk: one of another version stays there.
    fn rejected(&self, thread_id: &str) -> Vec<Value> {
        match self.state.get(REJECTED, thread_id) {
            Some(Value::Array(rows)) => rows,
            _ => Vec::new(),
        }
    }

    /// The messages of a thread the queue could not send, oldest first: they go back to its
    /// composer, with "Message not sent" and the reason.
    pub fn take_rejected(&self, thread_id: &str) -> Result<Vec<RejectedMessage>, StateError> {
        let read = |v: &Value| serde_json::from_value::<Rejected>(v.clone()).ok();
        let (list, other): (Vec<_>, Vec<_>) = self
            .rejected(thread_id)
            .into_iter()
            .partition(|v| read(v).is_some());
        if !list.is_empty() {
            let left = (!other.is_empty()).then_some(Value::Array(other));
            self.state.write(REJECTED, vec![(thread_id.into(), left)])?;
        }
        Ok(list
            .iter()
            .filter_map(read)
            .map(|r| RejectedMessage {
                text: r.text,
                reason: r.reason,
                // Sent again, it is a new message: the machine refused this one.
                turn: r.message.map(|m| OutgoingTurn {
                    run_id: None,
                    idempotency_key: None,
                    ..m.turn()
                }),
            })
            .collect())
    }

    /// Flushes now, then every 5 s while messages wait. `after` runs after each try. Drop it to
    /// stop.
    pub async fn keep_flushing(
        &self,
        calls: &dyn DaemonCalls,
        machine: &str,
        connected: &(dyn Fn() -> bool + Send + Sync),
        find: FindThread<'_>,
        after: &(dyn Fn() + Send + Sync),
    ) {
        loop {
            self.flush(calls, machine, connected, find).await;
            after();
            if !self.has_queued(machine) {
                return;
            }
            tokio::time::sleep(RETRY_EVERY).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    const DISPATCH: &str = "POST /api/dispatch";
    const MAC: &str = "http://mac";

    fn outbox() -> (Arc<DeviceState>, ThreadOutbox) {
        let d = DeviceState::in_memory();
        (d.clone(), ThreadOutbox::open(d).unwrap())
    }
    fn turn(thread: &str, text: &str) -> OutgoingTurn {
        OutgoingTurn {
            thread_id: thread.into(),
            text: text.into(),
            ..Default::default()
        }
    }
    fn with_file(text: &str) -> OutgoingTurn {
        OutgoingTurn {
            attachments: vec![TurnAttachment {
                hash_blake3: "h".into(),
                filename: "f".into(),
                mime: "m".into(),
                size_bytes: 1,
            }],
            ..turn("t", text)
        }
    }
    fn answers(list: &[u16]) -> Script {
        Script::new(list.iter().map(|s| (DISPATCH, *s, String::new())))
    }
    fn sent(s: &Script) -> Vec<(String, String, String)> {
        s.bodies
            .lock()
            .unwrap()
            .iter()
            .map(|b| {
                let v: Value = serde_json::from_str(b.as_deref().unwrap()).unwrap();
                let s = |v: &Value| v.as_str().unwrap().to_string();
                (
                    s(&v["command"]["text"]),
                    s(&v["command"]["run_id"]),
                    s(&v["idempotency_key"]),
                )
            })
            .collect()
    }
    fn texts(o: &ThreadOutbox, thread: &str) -> Vec<String> {
        o.messages(thread, 0)
            .into_iter()
            .map(|m| m.turn.text)
            .collect()
    }
    fn nobody(_: &str) -> Option<TargetThread> {
        None
    }
    async fn flush(o: &ThreadOutbox, calls: &Script) {
        o.flush(calls, MAC, &|| true, &nobody).await;
    }

    #[tokio::test]
    async fn a_delivered_message_leaves_the_device() {
        let (_, o) = outbox();
        let r = o
            .send(&answers(&[200]), MAC, turn("t", "Hi"), None)
            .await
            .unwrap();
        assert_eq!(r.outcome, MessageSendOutcome::Delivered);
        assert!(!o.holds("t"));
        let r = o
            .send(&answers(&[409]), MAC, turn("t", "Hi"), None)
            .await
            .unwrap();
        assert_eq!(
            (r.outcome, r.result.failure.as_deref()),
            (MessageSendOutcome::Refuse, Some(GENERIC))
        );
        assert!(!o.holds("t"));
    }

    #[tokio::test(start_paused = true)]
    async fn a_lost_answer_waits_and_goes_with_the_same_ids() {
        let (_, o) = outbox();
        let first = answers(&[0, 0, 0]);
        let r = o.send(&first, MAC, turn("t", "Hi"), None).await.unwrap();
        assert_eq!(r.outcome, MessageSendOutcome::Queue);
        let m = &o.messages("t", 0)[0];
        assert_eq!(m.footnote.as_deref(), Some("Will send when connected"));
        assert_eq!(m.failure, None);
        assert!(o.has_queued(MAC));
        let second = answers(&[200]);
        flush(&o, &second).await;
        assert_eq!(sent(&second)[0], sent(&first)[0]);
        assert!(!o.has_queued(MAC));
    }

    #[tokio::test(start_paused = true)]
    async fn a_failed_message_waits_for_retry() {
        let (_, o) = outbox();
        let r = o
            .send(&answers(&[0, 0, 0]), MAC, with_file("Hi"), None)
            .await
            .unwrap();
        assert_eq!(r.outcome, MessageSendOutcome::Fail);
        let m = o.messages("t", 0).remove(0);
        assert_eq!(m.state, MessageSendState::Failed);
        assert!(m.failure.unwrap().starts_with("Message not sent."));
        // The queue leaves it alone.
        flush(&o, &answers(&[])).await;
        let again = answers(&[200]);
        assert!(
            o.retry(&again, "http://other", &m.id, &nobody)
                .await
                .is_none()
        );
        let r = o.retry(&again, MAC, &m.id, &nobody).await.unwrap();
        assert_eq!(r.outcome, MessageSendOutcome::Delivered);
        assert_eq!(sent(&again)[0].1, m.turn.run_id.unwrap());
        assert!(o.retry(&again, MAC, &m.id, &nobody).await.is_none());
    }

    #[tokio::test(start_paused = true)]
    async fn the_queue_keeps_the_order_and_stops_at_a_busy_machine() {
        let (_, o) = outbox();
        for text in ["1", "2", "3"] {
            o.enqueue(MAC, turn("t", text)).unwrap();
        }
        let calls = answers(&[200, 503, 503, 503]);
        flush(&o, &calls).await;
        calls.done();
        assert_eq!(texts(&o, "t"), ["2", "3"]);
        // Not connected, or another machine: nothing goes.
        o.flush(&answers(&[]), MAC, &|| false, &nobody).await;
        o.flush(&answers(&[]), "http://other", &|| true, &nobody)
            .await;
        let calls = answers(&[200, 200]);
        flush(&o, &calls).await;
        assert_eq!(
            sent(&calls)
                .iter()
                .map(|s| s.0.as_str())
                .collect::<Vec<_>>(),
            ["2", "3"]
        );
    }

    #[tokio::test]
    async fn refused_texts_go_back_to_their_composer() {
        let (d, o) = outbox();
        o.enqueue(MAC, turn("t", "1")).unwrap();
        o.enqueue(MAC, turn("t", "2")).unwrap();
        o.enqueue(MAC, turn("u", "3")).unwrap();
        let calls = Script::new([
            (DISPATCH, 400, "Too long".to_string()),
            (DISPATCH, 404, String::new()),
            (DISPATCH, 200, String::new()),
        ]);
        flush(&o, &calls).await;
        assert!(!o.holds("t") && !o.holds("u"));
        // Even after a quit.
        let o = ThreadOutbox::open(d).unwrap();
        let back = o.take_rejected("t").unwrap();
        assert_eq!(back.len(), 2);
        assert_eq!(
            (back[0].text.as_str(), back[0].reason.as_str()),
            ("1", "Too long")
        );
        assert_eq!(
            (back[1].text.as_str(), back[1].reason.as_str()),
            ("2", GENERIC)
        );
        assert!(o.take_rejected("t").unwrap().is_empty());
    }

    /// `Script` answers when the test says so.
    struct Slow(tokio::sync::Notify, Script);
    impl DaemonCalls for Slow {
        fn call<'a>(
            &'a self,
            method: &'static str,
            path: String,
            body: Option<String>,
            timeout_ms: u64,
        ) -> crate::logic::calls::CallFuture<'a> {
            Box::pin(async move {
                self.0.notified().await;
                self.1.call(method, path, body, timeout_ms).await
            })
        }
    }

    const BUSY: &str = "thread is busy (state=running); use steer or queue instead";
    const FOLLOW: &str = "POST /api/threads/t/followup";
    const FOLLOWS: &str = "GET /api/threads/t/followups";
    fn queued(id: &str) -> String {
        format!(r#"{{"client_msg_id":"{id}","mode":"queue"}}"#)
    }
    fn running(_: &str) -> Option<TargetThread> {
        Some(TargetThread {
            provider_instance_id: "claude-default".into(),
            run_kind: "running".into(),
        })
    }

    /// I6: the thread runs because of this very message.
    #[tokio::test(start_paused = true)]
    async fn a_message_the_machine_has_is_not_sent_as_a_follow_up() {
        let (_, o) = outbox();
        let first = answers(&[0, 0, 0]);
        o.send(&first, MAC, turn("t", "deploy"), None)
            .await
            .unwrap();
        let again = answers(&[200]);
        o.flush(&again, MAC, &|| true, &running).await;
        assert_eq!(sent(&again)[0], sent(&first)[0]);
        assert!(!o.holds("t"));
    }

    /// I7: the first message starts a run, the others wait behind it.
    #[tokio::test]
    async fn a_queue_for_one_idle_thread_refuses_nothing() {
        let (_, o) = outbox();
        for text in ["one", "two"] {
            o.enqueue(MAC, turn("t", text)).unwrap();
        }
        let calls = Script::new([
            (DISPATCH, 200, String::new()),
            (DISPATCH, 400, BUSY.to_string()),
            (FOLLOW, 200, queued("fu_1")),
        ]);
        flush(&o, &calls).await;
        calls.done();
        assert!(!o.holds("t"));
        assert!(o.take_rejected("t").unwrap().is_empty());
    }

    /// A follow-up whose answer is lost waits, and goes again as the same follow-up.
    #[tokio::test(start_paused = true)]
    async fn a_lost_follow_up_is_looked_up_before_it_goes_again() {
        for (known, last) in [(true, None), (false, Some("queue_turn"))] {
            let (d, o) = outbox();
            let calls = Script::new([(FOLLOW, 0, String::new())]);
            let r = o
                .send(&calls, MAC, turn("t", "Hi"), running("t"))
                .await
                .unwrap();
            assert_eq!(r.outcome, MessageSendOutcome::Queue);
            let first: Value =
                serde_json::from_str(calls.bodies.lock().unwrap()[0].as_deref().unwrap()).unwrap();
            let id = first["client_msg_id"].as_str().unwrap().to_string();
            // Also after a quit.
            let o = ThreadOutbox::open(d).unwrap();
            let list = if known {
                format!("[{}]", queued(&id))
            } else {
                "[]".into()
            };
            let mut steps = vec![(FOLLOWS, 200, list)];
            steps.extend(last.map(|_| (DISPATCH, 200, String::new())));
            let calls = Script::new(steps);
            o.flush(&calls, MAC, &|| true, &nobody).await;
            calls.done();
            assert!(!o.holds("t"));
            if let Some(kind) = last {
                let sent: Value =
                    serde_json::from_str(calls.bodies.lock().unwrap()[1].as_deref().unwrap())
                        .unwrap();
                assert_eq!(sent["idempotency_key"], format!("followup_{id}"));
                assert_eq!(sent["command"]["type"], kind);
            }
        }
    }

    /// I8.
    #[tokio::test]
    async fn a_message_on_its_way_cannot_be_taken_back() {
        let (_, o) = outbox();
        let id = o.enqueue(MAC, turn("t", "edit me")).unwrap();
        let calls = Slow(tokio::sync::Notify::new(), answers(&[200]));
        let edit = async {
            tokio::task::yield_now().await;
            let taken = o.take(&id).unwrap();
            calls.0.notify_one();
            taken
        };
        let up = || true;
        let (_, taken) = tokio::join!(o.flush(&calls, MAC, &up, &nobody), edit);
        assert_eq!(taken, None);
        assert!(!o.holds("t"));
    }

    /// I9: the screen that sent the message closes before the answer.
    #[tokio::test]
    async fn a_send_whose_caller_goes_away_is_not_sending_for_ever() {
        for (t, state) in [
            (turn("t", "Hi"), MessageSendState::Queued),
            (with_file("Hi"), MessageSendState::Failed),
        ] {
            let (_, o) = outbox();
            let calls = Slow(tokio::sync::Notify::new(), answers(&[]));
            {
                let send = o.send(&calls, MAC, t, None);
                tokio::pin!(send);
                assert!(futures_util::poll!(&mut send).is_pending());
                assert_eq!(o.messages("t", 0)[0].state, MessageSendState::Sending);
                assert_eq!(o.take(&o.messages("t", 0)[0].id).unwrap(), None);
            }
            assert_eq!(o.messages("t", 0)[0].state, state);
        }
    }

    #[tokio::test]
    async fn a_refused_message_keeps_its_files_and_stays_when_the_disk_is_full() {
        let (d, o) = outbox();
        o.enqueue(MAC, with_file("Hi")).unwrap();
        d.refuse_writes(REJECTED, 0);
        flush(&o, &answers(&[409])).await;
        assert_eq!(texts(&o, "t"), ["Hi"], "in the outbox, not lost");
        d.refuse_writes(REJECTED, 9);
        flush(&o, &answers(&[409])).await;
        let back = o.take_rejected("t").unwrap().remove(0);
        let turn = back.turn.unwrap();
        assert_eq!((turn.attachments.len(), turn.run_id), (1, None));
        assert!(!o.holds("t"));
    }

    #[test]
    fn the_order_does_not_follow_the_clock() {
        let (_, o) = outbox();
        for (text, at) in [("1", 5_000), ("2", 9_000), ("3", 1_000), ("4", 2_000)] {
            let mut m = o.new_entry(MAC, turn("t", text), MessageSendState::Queued);
            m.created_at_ms = at;
            o.save(&m).unwrap();
        }
        assert_eq!(texts(&o, "t"), ["1", "2", "3", "4"]);
    }

    #[tokio::test]
    async fn a_blank_message_never_holds_the_queue() {
        let (_, o) = outbox();
        assert!(o.enqueue(MAC, turn("t", " \n")).is_err());
        assert!(
            o.send(&answers(&[]), MAC, turn("t", ""), None)
                .await
                .is_err()
        );
        // One that an older version kept.
        let blank = o.new_entry(MAC, turn("t", " "), MessageSendState::Queued);
        o.save(&blank).unwrap();
        o.enqueue(MAC, turn("t", "Hi")).unwrap();
        let calls = answers(&[200]);
        flush(&o, &calls).await;
        assert_eq!(sent(&calls)[0].0, "Hi");
        assert!(!o.holds("t"));
    }

    #[test]
    fn a_send_cut_by_a_quit_is_queued_again_or_failed_with_files() {
        let (d, o) = outbox();
        for t in [turn("t", "plain"), with_file("file")] {
            let m = o.new_entry(MAC, t, MessageSendState::Sending);
            o.save(&m).unwrap();
        }
        let o = ThreadOutbox::open(d).unwrap();
        let states: Vec<_> = o.messages("t", 0).into_iter().map(|m| m.state).collect();
        assert_eq!(states, [MessageSendState::Queued, MessageSendState::Failed]);
    }

    /// The phone app's own entries, one of them from before the send states.
    #[test]
    fn reads_what_the_phone_app_saves() {
        let (d, o) = outbox();
        let raw =
            r#"{"id":"msg_1","threadId":"t","text":"Old","createdAtMs":5,"runtimeMode":"auto"}"#;
        d.put(BUCKET, "msg_1", serde_json::from_str(raw).unwrap())
            .unwrap();
        let m = &o.messages("t", 0)[0];
        assert_eq!(
            (m.state, m.turn.runtime_mode.as_deref()),
            (MessageSendState::Queued, Some("auto"))
        );
        assert!(o.has_queued("http://any"));
        let taken = o.take("msg_1").unwrap().unwrap();
        assert_eq!(taken.text, "Old");
        assert_eq!(o.take("msg_1").unwrap(), None);
    }

    #[tokio::test(start_paused = true)]
    async fn flushes_every_five_seconds_while_messages_wait() {
        let (_, o) = outbox();
        o.enqueue(MAC, turn("t", "1")).unwrap();
        let calls = answers(&[429, 429, 200]);
        let start = tokio::time::Instant::now();
        let tries = std::sync::atomic::AtomicU32::new(0);
        let count = || {
            tries.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        };
        o.keep_flushing(&calls, MAC, &|| true, &nobody, &count)
            .await;
        calls.done();
        assert_eq!(tries.into_inner(), 3);
        assert_eq!(start.elapsed(), RETRY_EVERY * 2);
    }
}
