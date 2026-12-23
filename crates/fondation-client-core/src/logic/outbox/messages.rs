//! The message outbox (APPLOGIC-001, `MobileThreadB1Outbox.swift`): every message sent into a
//! thread goes through it, so each bubble has one visible state, and a message the machine did
//! not take survives a quit.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde::{Deserialize, Serialize};

use super::send_state::{
    MessageSendOutcome, MessageSendState, QueueOutcome, message_footnote, message_send_outcome,
    queue_outcome,
};
use crate::cache::now_ms;
use crate::logic::calls::DaemonCalls;
use crate::logic::composer::send::{OutgoingTurn, TargetThread, TurnSendResult, send_turn};
use crate::logic::composer::{TurnAttachment, new_key, new_run_id};
use crate::logic::failures::GENERIC;
use crate::logic::models::routing::TurnOptions;
use crate::logic::state::{DeviceState, StateError};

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
    /// Order of two messages of the same millisecond.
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct RejectedMessage {
    pub text: String,
    pub reason: String,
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
                m.state = Some(if m.files().is_empty() {
                    MessageSendState::Queued
                } else {
                    MessageSendState::Failed
                });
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
        all.sort_by_key(|m| (m.created_at_ms, m.seq));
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

    fn new_entry(&self, machine: &str, turn: OutgoingTurn, state: MessageSendState) -> Entry {
        let id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let seq = self.entries().last().map_or(0, |m| m.seq + 1);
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
        let m = self.new_entry(machine, turn, MessageSendState::Queued);
        self.save(&m)?;
        Ok(m.id)
    }

    /// "Edit" and "Delete": the message leaves the outbox.
    pub fn take(&self, id: &str) -> Result<Option<OutgoingTurn>, StateError> {
        let Some(m) = self.entry(id) else {
            return Ok(None);
        };
        self.state.delete(BUCKET, id)?;
        self.live().sending_since.remove(id);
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
        let m = self.new_entry(machine, turn, MessageSendState::Sending);
        self.save(&m)?;
        Ok(self.perform(calls, m, target).await)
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
        Some(self.perform(calls, m, target).await)
    }

    async fn perform(
        &self,
        calls: &dyn DaemonCalls,
        m: Entry,
        target: Option<TargetThread>,
    ) -> DirectSend {
        self.update(&m.id, |m| {
            m.state = Some(MessageSendState::Sending);
            m.failure = None;
        });
        self.live().sending_since.insert(m.id.clone(), now_ms());
        let result = send_turn(calls, m.turn(), target).await;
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
            // Taken back or sent another way meanwhile.
            let Some(m) = self.entry(&m.id).filter(queued) else {
                continue;
            };
            self.live().flushing = Some(m.id.clone());
            let result = send_turn(calls, m.turn(), find(&m.thread_id)).await;
            self.live().flushing = None;
            match queue_outcome(result.status) {
                QueueOutcome::RetryLater => return,
                QueueOutcome::Refused => self.reject(&m, result.failure),
                QueueOutcome::Sent => {}
            }
            self.remove(&m.id);
        }
    }

    /// Kept on disk until the composer of the thread takes it.
    fn reject(&self, m: &Entry, reason: Option<String>) {
        let mut list = self.rejected(&m.thread_id);
        list.push(RejectedMessage {
            text: m.text.clone(),
            reason: reason.unwrap_or_else(|| GENERIC.into()),
        });
        if let Err(e) = self
            .state
            .put(REJECTED, &m.thread_id, serde_json::json!(list))
        {
            tracing::error!("outbox: {e}");
        }
    }

    fn rejected(&self, thread_id: &str) -> Vec<RejectedMessage> {
        self.state
            .get(REJECTED, thread_id)
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default()
    }

    /// The texts of a thread the queue could not send, oldest first: they go back to its
    /// composer, with "Message not sent" and the reason.
    pub fn take_rejected(&self, thread_id: &str) -> Result<Vec<RejectedMessage>, StateError> {
        let list = self.rejected(thread_id);
        if !list.is_empty() {
            self.state.delete(REJECTED, thread_id)?;
        }
        Ok(list)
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
    use serde_json::Value;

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
