//! Latest full capture per bot, long-polled by the Screen tab.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use parking_lot::Mutex;
use tokio::sync::Notify;

#[derive(Default)]
struct Slot {
    jpeg: Option<(Arc<Vec<u8>>, String)>,
    changed: Arc<Notify>,
}

/// Latest full capture per bot, tagged with a counter so viewers can wait for a newer one.
/// Memory only: nothing is written to disk.
#[derive(Default)]
pub struct ScreenSlots {
    slots: Mutex<HashMap<String, Slot>>,
    counter: AtomicU64,
}

impl ScreenSlots {
    pub fn new() -> Self {
        Self::default()
    }

    /// Stores the capture under a new tag and wakes the viewers of this bot.
    pub fn set(&self, bot_id: &str, jpeg: Vec<u8>) {
        let tag = (self.counter.fetch_add(1, Ordering::Relaxed) + 1).to_string();
        let mut slots = self.slots.lock();
        let slot = slots.entry(bot_id.to_string()).or_default();
        slot.jpeg = Some((Arc::new(jpeg), tag));
        slot.changed.notify_waiters();
    }

    /// Drops the bot's slot (the bot is deleted); waiting viewers time out.
    pub fn remove(&self, bot_id: &str) {
        if let Some(slot) = self.slots.lock().remove(bot_id) {
            slot.changed.notify_waiters();
        }
    }

    pub fn latest(&self, bot_id: &str) -> Option<Arc<Vec<u8>>> {
        self.current(bot_id).map(|(jpeg, _)| jpeg)
    }

    fn current(&self, bot_id: &str) -> Option<(Arc<Vec<u8>>, String)> {
        self.slots.lock().get(bot_id).and_then(|s| s.jpeg.clone())
    }

    fn changed(&self, bot_id: &str) -> Arc<Notify> {
        self.slots
            .lock()
            .entry(bot_id.to_string())
            .or_default()
            .changed
            .clone()
    }

    /// The latest capture when its tag differs from `since`; otherwise waits up to `wait`
    /// for a new one. `None` when nothing newer arrived in time.
    pub async fn next(
        &self,
        bot_id: &str,
        since: Option<&str>,
        wait: Duration,
    ) -> Option<(Arc<Vec<u8>>, String)> {
        let deadline = tokio::time::Instant::now() + wait;
        let changed = self.changed(bot_id);
        loop {
            // Registered before the check, so a `set` between the check and the wait is seen.
            let notified = changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if let Some((jpeg, tag)) = self.current(bot_id)
                && Some(tag.as_str()) != since
            {
                return Some((jpeg, tag));
            }
            if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return None;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn screen_slot_long_poll_wakes_on_new_capture() {
        let slots = Arc::new(ScreenSlots::new());
        slots.set("bot_a", vec![1]);
        let (first, tag) = slots
            .next("bot_a", None, Duration::from_millis(10))
            .await
            .expect("a capture is there");
        assert_eq!(*first, vec![1]);
        let s = slots.clone();
        let since = tag.clone();
        let waiter =
            tokio::spawn(
                async move { s.next("bot_a", Some(&since), Duration::from_secs(5)).await },
            );
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert!(!waiter.is_finished());
        slots.set("bot_a", vec![2]);
        let (jpeg, tag2) = tokio::time::timeout(Duration::from_secs(1), waiter)
            .await
            .expect("woken before the wait ends")
            .unwrap()
            .expect("new capture");
        assert_eq!(*jpeg, vec![2]);
        assert_ne!(tag2, tag);
        assert_eq!(*slots.latest("bot_a").unwrap(), vec![2]);
    }

    #[tokio::test(start_paused = true)]
    async fn long_poll_times_out_without_change() {
        let slots = ScreenSlots::new();
        assert!(slots.latest("bot_a").is_none());
        assert!(
            slots
                .next("bot_a", None, Duration::from_secs(2))
                .await
                .is_none()
        );
        slots.set("bot_a", vec![1]);
        let (_, tag) = slots.next("bot_a", None, Duration::ZERO).await.unwrap();
        assert!(
            slots
                .next("bot_a", Some(&tag), Duration::from_secs(2))
                .await
                .is_none()
        );
    }

    #[test]
    fn remove_drops_the_capture() {
        let slots = ScreenSlots::new();
        slots.set("bot_a", vec![1]);
        slots.remove("bot_a");
        assert!(slots.latest("bot_a").is_none());
    }

    #[tokio::test]
    async fn slots_are_per_bot() {
        let slots = ScreenSlots::new();
        slots.set("bot_a", vec![1]);
        assert!(slots.latest("bot_b").is_none());
        assert!(
            slots
                .next("bot_b", None, Duration::from_millis(20))
                .await
                .is_none()
        );
    }
}
