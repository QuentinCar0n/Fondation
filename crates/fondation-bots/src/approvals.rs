//! Waiters for approval cards. The card is opened through `BotHost`; the user answer comes
//! back through `resolve` (from the thread approval route) and wakes the waiting tool call.
//! A card belongs to the bot's home thread: an answer given on another thread is ignored.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use parking_lot::Mutex;
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;

/// Prefix of request ids owned by bots; other ids go to the regular adapter.
pub const BOT_REQUEST_PREFIX: &str = "botreq_";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CardAnswer {
    Once,
    /// Allow for the session (= current turn).
    Session,
    Deny,
    Timeout,
    Stopped,
}

/// A registered waiter. Dropping it unresolved removes its entry from the pending map.
pub struct PendingCard {
    pending: Arc<Mutex<HashMap<String, Waiter>>>,
    request_id: String,
    rx: oneshot::Receiver<CardAnswer>,
}

impl PendingCard {
    pub async fn wait(mut self, timeout: Duration, cancel: &CancellationToken) -> CardAnswer {
        tokio::select! {
            r = &mut self.rx => r.unwrap_or(CardAnswer::Stopped),
            () = tokio::time::sleep(timeout) => CardAnswer::Timeout,
            () = cancel.cancelled() => CardAnswer::Stopped,
        }
    }
}

impl Drop for PendingCard {
    fn drop(&mut self) {
        self.pending.lock().remove(&self.request_id);
    }
}

/// The bot and the home thread a card was opened in, and where its answer goes.
struct Waiter {
    bot_id: String,
    thread_id: String,
    tx: oneshot::Sender<CardAnswer>,
    /// Title, detail and opening time of the card once it shows ([`Approvals::describe`]):
    /// the Today feed lists it (SPEC 13.6).
    info: Option<(String, String, i64)>,
}

/// A card that waits for the user, as the Today feed shows it.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingCardInfo {
    pub request_id: String,
    pub thread_id: String,
    pub title: String,
    pub detail: String,
    pub opened_at: i64,
}

#[derive(Default)]
pub struct Approvals {
    pending: Arc<Mutex<HashMap<String, Waiter>>>,
}

impl Approvals {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn new_request_id(&self) -> String {
        format!("{BOT_REQUEST_PREFIX}{}", uuid::Uuid::new_v4().simple())
    }

    /// Registers the waiter immediately (synchronously), so an answer that arrives before the
    /// first await is not lost. Open the card after this call, in `thread_id` (the bot's home
    /// thread): only an answer on that thread resolves it.
    pub fn register(&self, bot_id: &str, thread_id: &str, request_id: &str) -> PendingCard {
        let (tx, rx) = oneshot::channel();
        self.pending.lock().insert(
            request_id.to_string(),
            Waiter {
                bot_id: bot_id.to_string(),
                thread_id: thread_id.to_string(),
                tx,
                info: None,
            },
        );
        PendingCard {
            pending: self.pending.clone(),
            request_id: request_id.to_string(),
            rx,
        }
    }

    /// Register then wait for an answer, the timeout or a stop.
    pub async fn wait(
        &self,
        bot_id: &str,
        thread_id: &str,
        request_id: &str,
        timeout: Duration,
        cancel: &CancellationToken,
    ) -> CardAnswer {
        self.register(bot_id, thread_id, request_id)
            .wait(timeout, cancel)
            .await
    }

    /// Delivers the user answer given on `thread_id`. False when the id is not a pending bot
    /// card, or when the card belongs to another thread (the card keeps waiting).
    pub fn resolve(
        &self,
        thread_id: &str,
        request_id: &str,
        approved: bool,
        text: Option<&str>,
    ) -> bool {
        let tx = {
            let mut pending = self.pending.lock();
            match pending.get(request_id) {
                None => return false,
                Some(w) if w.thread_id != thread_id => {
                    tracing::warn!(bot_id = %w.bot_id, "bot_card_answer_wrong_thread");
                    return false;
                }
                Some(_) => {}
            }
            match pending.remove(request_id) {
                Some(w) => w.tx,
                None => return false,
            }
        };
        let answer = if approved && text == Some(fondation_protocol::APPROVE_SESSION_TEXT) {
            CardAnswer::Session
        } else if approved {
            CardAnswer::Once
        } else {
            CardAnswer::Deny
        };
        let _ = tx.send(answer);
        true
    }

    /// Records what the open card shows (title, detail, when). No effect once it is answered.
    pub fn describe(&self, request_id: &str, title: &str, detail: &str, at_ms: i64) {
        if let Some(w) = self.pending.lock().get_mut(request_id) {
            w.info = Some((title.to_string(), detail.to_string(), at_ms));
        }
    }

    /// The shown cards of `bot_id` that wait for an answer, oldest first.
    pub fn pending_for(&self, bot_id: &str) -> Vec<PendingCardInfo> {
        let mut v: Vec<PendingCardInfo> = self
            .pending
            .lock()
            .iter()
            .filter(|(_, w)| w.bot_id == bot_id)
            .filter_map(|(id, w)| {
                let (title, detail, opened_at) = w.info.clone()?;
                Some(PendingCardInfo {
                    request_id: id.clone(),
                    thread_id: w.thread_id.clone(),
                    title,
                    detail,
                    opened_at,
                })
            })
            .collect();
        v.sort_by_key(|c| c.opened_at);
        v
    }

    pub fn stop_bot(&self, bot_id: &str) {
        let mut pending = self.pending.lock();
        let ids: Vec<String> = pending
            .iter()
            .filter(|(_, w)| w.bot_id == bot_id)
            .map(|(id, _)| id.clone())
            .collect();
        for id in ids {
            if let Some(w) = pending.remove(&id) {
                let _ = w.tx.send(CardAnswer::Stopped);
            }
        }
    }

    pub fn stop_all(&self) {
        for (_, w) in self.pending.lock().drain() {
            let _ = w.tx.send(CardAnswer::Stopped);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    /// Registers synchronously, then waits on a task: no scheduling crutch needed.
    fn spawn_wait(
        a: &Arc<Approvals>,
        bot: &str,
        id: &str,
        t: Duration,
        c: &CancellationToken,
    ) -> tokio::task::JoinHandle<CardAnswer> {
        let c = c.clone();
        let reg = a.register(bot, "t1", id);
        tokio::spawn(async move { reg.wait(t, &c).await })
    }

    #[tokio::test]
    async fn resolve_wakes_waiter_once() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        assert!(a.resolve("t1", "botreq_1", true, None));
        assert_eq!(h.await.unwrap(), CardAnswer::Once);
        assert!(!a.resolve("t1", "botreq_1", true, None));
    }

    #[tokio::test]
    async fn approve_session_text_maps_to_session() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        a.resolve(
            "t1",
            "botreq_1",
            true,
            Some(fondation_protocol::APPROVE_SESSION_TEXT),
        );
        assert_eq!(h.await.unwrap(), CardAnswer::Session);
    }

    #[tokio::test]
    async fn deny_maps_to_deny() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        a.resolve("t1", "botreq_1", false, Some("no thanks"));
        assert_eq!(h.await.unwrap(), CardAnswer::Deny);
    }

    #[tokio::test]
    async fn resolve_before_first_await_is_not_lost() {
        let a = Approvals::new();
        let c = CancellationToken::new();
        let pending = a.register("b1", "t1", "botreq_1");
        assert!(a.resolve("t1", "botreq_1", true, None));
        assert_eq!(
            pending.wait(Duration::from_secs(60), &c).await,
            CardAnswer::Once
        );
    }

    #[test]
    fn dropped_pending_card_removes_entry() {
        let a = Approvals::new();
        drop(a.register("b1", "t1", "botreq_1"));
        assert!(!a.resolve("t1", "botreq_1", true, None));
    }

    #[tokio::test]
    async fn denied_with_session_text_is_deny() {
        let a = Approvals::new();
        let pending = a.register("b1", "t1", "botreq_1");
        assert!(a.resolve(
            "t1",
            "botreq_1",
            false,
            Some(fondation_protocol::APPROVE_SESSION_TEXT)
        ));
        let c = CancellationToken::new();
        assert_eq!(
            pending.wait(Duration::from_secs(1), &c).await,
            CardAnswer::Deny
        );
    }

    #[test]
    fn unknown_request_is_not_ours() {
        assert!(!Approvals::new().resolve("t1", "req_other", true, None));
    }

    #[tokio::test(start_paused = true)]
    async fn timeout_answers_timeout() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(1800), &c);
        tokio::time::advance(Duration::from_secs(1801)).await;
        assert_eq!(h.await.unwrap(), CardAnswer::Timeout);
        assert!(!a.resolve("t1", "botreq_1", true, None));
    }

    #[tokio::test]
    async fn stop_answers_pending_cards_with_stopped() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h1 = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        let h2 = spawn_wait(&a, "b2", "botreq_2", Duration::from_secs(60), &c);
        let h3 = spawn_wait(&a, "b2", "botreq_3", Duration::from_secs(60), &c);
        a.stop_bot("b1");
        assert_eq!(h1.await.unwrap(), CardAnswer::Stopped);
        a.stop_all();
        assert_eq!(h2.await.unwrap(), CardAnswer::Stopped);
        assert_eq!(h3.await.unwrap(), CardAnswer::Stopped);
    }

    #[tokio::test]
    async fn cancel_token_answers_stopped() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        c.cancel();
        assert_eq!(h.await.unwrap(), CardAnswer::Stopped);
    }

    #[tokio::test]
    async fn answer_on_another_thread_is_ignored() {
        let a = Approvals::new();
        let pending = a.register("b1", "t1", "botreq_1");
        // Another thread (another bot's home thread, an ordinary thread): not resolved, and
        // the card keeps waiting for its own thread.
        assert!(!a.resolve("t2", "botreq_1", true, None));
        assert!(!a.resolve("", "botreq_1", false, None));
        assert!(a.resolve("t1", "botreq_1", false, None));
        let c = CancellationToken::new();
        assert_eq!(
            pending.wait(Duration::from_secs(1), &c).await,
            CardAnswer::Deny
        );
    }

    #[test]
    fn request_ids_carry_prefix() {
        let a = Approvals::new();
        let (x, y) = (a.new_request_id(), a.new_request_id());
        assert!(x.starts_with(BOT_REQUEST_PREFIX));
        assert_ne!(x, y);
    }
}
