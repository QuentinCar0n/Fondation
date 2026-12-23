//! Watching a small list of the machine (`LongPoll.swift`): the machine holds the request until
//! the list changes, so an idle window costs two requests a minute and a change comes at once.
//! For the browser tabs, the approval requests of devices, the interventions of a browser.

use std::sync::{Arc, Mutex, MutexGuard};

use crate::request::QueryItem;

const WAIT_S: u32 = 25;

/// The next request. Give each list its own connection: a held request must not block others.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LongPollRequest {
    /// Wait this long before sending it.
    pub delay_ms: u64,
    /// `wait=25`, or nothing.
    pub query: Vec<QueryItem>,
    /// Header `If-None-Match`.
    pub etag: Option<String>,
    pub timeout_ms: u64,
}

#[derive(Default)]
struct Poll {
    etag: Option<String>,
    answered: bool,
    /// The last try failed, or came back at once without news.
    pause: bool,
}

/// One list. Call `next`, send, `answered`, and so on; stop when the screen goes.
#[derive(uniffi::Object)]
pub struct LongPoll {
    fallback_ms: u64,
    inner: Mutex<Poll>,
}

impl LongPoll {
    fn lock(&self) -> MutexGuard<'_, Poll> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl LongPoll {
    /// `fallback_ms`: the pace with an older machine, which does not hold requests, and the wait
    /// after an error.
    #[uniffi::constructor]
    pub fn new(fallback_ms: u64) -> Arc<Self> {
        Arc::new(Self {
            fallback_ms,
            inner: Mutex::default(),
        })
    }

    pub fn next(&self) -> LongPollRequest {
        let p = self.lock();
        let plain = p.answered && p.etag.is_none();
        let wait = p.etag.as_ref().map(|_| QueryItem {
            name: "wait".into(),
            value: WAIT_S.to_string(),
        });
        LongPollRequest {
            // An older machine that also failed waits twice, as in Swift.
            delay_ms: self.fallback_ms * (u64::from(plain) + u64::from(p.pause)),
            query: wait.into_iter().collect(),
            // Above the 30 s the machine may hold it.
            timeout_ms: if p.etag.is_some() { 45_000 } else { 15_000 },
            etag: p.etag.clone(),
        }
    }

    /// Status (0: no answer), the header `ETag`, and how long it took. True: the body is the new
    /// list. The first answer always is.
    pub fn answered(&self, status: u16, etag: Option<String>, took_ms: u64) -> bool {
        let mut p = self.lock();
        p.pause = match status {
            200 => {
                p.answered = true;
                p.etag = etag;
                false
            }
            // Nothing changed. One that comes back at once was not held: do not spin.
            304 => took_ms < 1_000,
            _ => true,
        };
        status == 200
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from `LongPoll.next`.
    #[test]
    fn the_machine_holds_the_request_when_it_can() {
        let p = LongPoll::new(3_000);
        let first = p.next();
        assert_eq!(
            (first.delay_ms, first.query.len(), first.etag),
            (0, 0, None)
        );
        assert!(p.answered(200, Some("e1".into()), 5));
        let held = p.next();
        assert_eq!((held.delay_ms, held.timeout_ms), (0, 45_000));
        assert_eq!(
            (held.query[0].value.as_str(), held.etag.as_deref()),
            ("25", Some("e1"))
        );
        assert!(!p.answered(304, None, 25_000));
        assert_eq!(p.next().delay_ms, 0);
        assert!(!p.answered(304, None, 10));
        assert_eq!(p.next().delay_ms, 3_000);
        assert!(!p.answered(0, None, 10));
        let again = p.next();
        assert_eq!((again.delay_ms, again.etag.as_deref()), (3_000, Some("e1")));
    }

    #[test]
    fn an_older_machine_is_asked_at_its_pace() {
        let p = LongPoll::new(3_000);
        assert!(p.answered(200, None, 5));
        let next = p.next();
        assert_eq!((next.delay_ms, next.query.len()), (3_000, 0));
        assert!(p.answered(200, None, 5));
    }
}
