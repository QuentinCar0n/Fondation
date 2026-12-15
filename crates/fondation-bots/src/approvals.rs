//! Waiters for approval cards. The card is opened through `BotHost`; the user answer comes
//! back through `resolve` (from the thread approval route) and wakes the waiting tool call.

use std::collections::HashMap;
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

type Waiter = (String, oneshot::Sender<CardAnswer>);

#[derive(Default)]
pub struct Approvals {
    pending: Mutex<HashMap<String, Waiter>>,
}

impl Approvals {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn new_request_id(&self) -> String {
        format!("{BOT_REQUEST_PREFIX}{}", uuid::Uuid::new_v4().simple())
    }

    /// Registers the waiter, then waits for an answer, the timeout or a stop.
    /// Poll it before opening the card so a fast answer cannot be missed.
    pub async fn wait(
        &self,
        bot_id: &str,
        request_id: &str,
        timeout: Duration,
        cancel: &CancellationToken,
    ) -> CardAnswer {
        let (tx, rx) = oneshot::channel();
        self.pending
            .lock()
            .insert(request_id.to_string(), (bot_id.to_string(), tx));
        let answer = tokio::select! {
            r = rx => r.unwrap_or(CardAnswer::Stopped),
            () = tokio::time::sleep(timeout) => CardAnswer::Timeout,
            () = cancel.cancelled() => CardAnswer::Stopped,
        };
        self.pending.lock().remove(request_id);
        answer
    }

    /// Delivers the user answer. False when the id is not a pending bot card.
    pub fn resolve(&self, request_id: &str, approved: bool, text: Option<&str>) -> bool {
        let Some((_, tx)) = self.pending.lock().remove(request_id) else {
            return false;
        };
        let answer = if text == Some(fondation_protocol::APPROVE_SESSION_TEXT) {
            CardAnswer::Session
        } else if approved {
            CardAnswer::Once
        } else {
            CardAnswer::Deny
        };
        let _ = tx.send(answer);
        true
    }

    pub fn stop_bot(&self, bot_id: &str) {
        let mut pending = self.pending.lock();
        let ids: Vec<String> = pending
            .iter()
            .filter(|(_, (b, _))| b == bot_id)
            .map(|(id, _)| id.clone())
            .collect();
        for id in ids {
            if let Some((_, tx)) = pending.remove(&id) {
                let _ = tx.send(CardAnswer::Stopped);
            }
        }
    }

    pub fn stop_all(&self) {
        for (_, (_, tx)) in self.pending.lock().drain() {
            let _ = tx.send(CardAnswer::Stopped);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn spawn_wait(
        a: &Arc<Approvals>,
        bot: &str,
        id: &str,
        t: Duration,
        c: &CancellationToken,
    ) -> tokio::task::JoinHandle<CardAnswer> {
        let (a, bot, id, c) = (a.clone(), bot.to_string(), id.to_string(), c.clone());
        tokio::spawn(async move { a.wait(&bot, &id, t, &c).await })
    }

    async fn settle() {
        for _ in 0..5 {
            tokio::task::yield_now().await;
        }
    }

    #[tokio::test]
    async fn resolve_wakes_waiter_once() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        settle().await;
        assert!(a.resolve("botreq_1", true, None));
        assert_eq!(h.await.unwrap(), CardAnswer::Once);
        assert!(!a.resolve("botreq_1", true, None));
    }

    #[tokio::test]
    async fn approve_session_text_maps_to_session() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        settle().await;
        a.resolve(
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
        settle().await;
        a.resolve("botreq_1", false, Some("no thanks"));
        assert_eq!(h.await.unwrap(), CardAnswer::Deny);
    }

    #[test]
    fn unknown_request_is_not_ours() {
        assert!(!Approvals::new().resolve("req_other", true, None));
    }

    #[tokio::test(start_paused = true)]
    async fn timeout_answers_timeout() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(1800), &c);
        settle().await;
        tokio::time::advance(Duration::from_secs(1801)).await;
        assert_eq!(h.await.unwrap(), CardAnswer::Timeout);
        assert!(!a.resolve("botreq_1", true, None));
    }

    #[tokio::test]
    async fn stop_answers_pending_cards_with_stopped() {
        let a = Arc::new(Approvals::new());
        let c = CancellationToken::new();
        let h1 = spawn_wait(&a, "b1", "botreq_1", Duration::from_secs(60), &c);
        let h2 = spawn_wait(&a, "b2", "botreq_2", Duration::from_secs(60), &c);
        let h3 = spawn_wait(&a, "b2", "botreq_3", Duration::from_secs(60), &c);
        settle().await;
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
        settle().await;
        c.cancel();
        assert_eq!(h.await.unwrap(), CardAnswer::Stopped);
    }

    #[test]
    fn request_ids_carry_prefix() {
        let a = Approvals::new();
        let (x, y) = (a.new_request_id(), a.new_request_id());
        assert!(x.starts_with(BOT_REQUEST_PREFIX));
        assert_ne!(x, y);
    }
}
