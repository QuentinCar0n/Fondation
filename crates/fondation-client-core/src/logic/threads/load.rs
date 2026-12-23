//! The first page of the open thread, when it does not load (`FondationAPI+ThreadLoad.swift`): it
//! is asked again while the thread stays open, and after a few failures the screen shows the
//! error with Retry.

use std::sync::{Mutex, MutexGuard};

/// Failures before the screen shows the error (retries go on behind it).
const FAILURES_SHOWN: u32 = 3;
/// Automatic retries before only the Retry button asks again.
const AUTO_RETRIES: u32 = 8;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadLoadFailure {
    pub thread_id: String,
    pub message: String,
}

#[derive(Default)]
struct State {
    thread: Option<String>,
    failures: u32,
    shown: Option<ThreadLoadFailure>,
}

/// Follows the thread on screen. The app waits and loads; this says when.
#[derive(Default, uniffi::Object)]
pub struct ThreadLoadRetry {
    state: Mutex<State>,
}

/// Wait before the next try: 0.5 s, then 2, 4 and 8 s (4 s at most while the machine is not
/// connected), plus up to 25 %.
fn delay_ms(failures: u32, host_offline: bool, random: f64) -> u64 {
    let raw = if failures == 1 {
        0.5
    } else {
        let cap = if host_offline { 4.0 } else { 8.0 };
        f64::from(2u32.pow((failures - 1).min(16))).min(cap)
    };
    (raw * (1.0 + 0.25 * random.clamp(0.0, 1.0)) * 1000.0).round() as u64
}

impl ThreadLoadRetry {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl ThreadLoadRetry {
    #[uniffi::constructor]
    pub fn new() -> std::sync::Arc<Self> {
        Default::default()
    }

    /// Another thread is open, or Retry was tapped: load now, from a fresh start.
    pub fn reset(&self, thread_id: Option<String>) {
        *self.state() = State {
            thread: thread_id,
            ..State::default()
        };
    }

    /// The page of a thread came.
    pub fn loaded(&self, thread_id: String) {
        let ours = self.state().thread.as_ref() == Some(&thread_id);
        if ours {
            self.reset(Some(thread_id));
        }
    }

    /// The page of the open thread did not load. Answers how long to wait before the next try
    /// (cancel it when another thread opens); `None`: only Retry asks again. `random`: 0 to 1.
    pub fn failed(
        &self,
        thread_id: String,
        message: String,
        host_offline: bool,
        random: f64,
    ) -> Option<u64> {
        let mut s = self.state();
        if s.thread.as_ref() != Some(&thread_id) {
            *s = State {
                thread: Some(thread_id.clone()),
                ..State::default()
            };
        }
        s.failures += 1;
        if s.failures >= FAILURES_SHOWN {
            s.shown = Some(ThreadLoadFailure { thread_id, message });
        }
        (s.failures <= AUTO_RETRIES).then(|| delay_ms(s.failures, host_offline, random))
    }

    /// The error to show for a thread that has no page on screen.
    pub fn failure(&self, thread_id: String, has_page: bool) -> Option<ThreadLoadFailure> {
        self.state()
            .shown
            .clone()
            .filter(|f| f.thread_id == thread_id && !has_page)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from `threadPageLoadFailed`.
    #[test]
    fn retries_then_leaves_it_to_the_button() {
        let r = ThreadLoadRetry::new();
        let fail = |offline| r.failed("t".into(), "No answer".into(), offline, 0.0);
        let shown = || r.failure("t".into(), false).is_some();
        assert_eq!(fail(false), Some(500));
        assert_eq!(fail(false), Some(2000));
        assert!(!shown());
        assert_eq!(fail(false), Some(4000));
        assert!(shown());
        assert!(r.failure("t".into(), true).is_none());
        assert!(r.failure("other".into(), false).is_none());
        assert_eq!(fail(true), Some(4000));
        for _ in 5..=8 {
            assert_eq!(fail(false), Some(8000));
        }
        assert_eq!(fail(false), None);
        r.reset(Some("t".into()));
        assert!(!shown());
        assert_eq!(fail(false), Some(500));
    }

    #[test]
    fn a_page_or_another_thread_starts_over() {
        let r = ThreadLoadRetry::new();
        let fail = |t: &str| r.failed(t.into(), "x".into(), false, 1.0);
        for _ in 0..3 {
            fail("a");
        }
        r.loaded("b".into());
        assert!(r.failure("a".into(), false).is_some());
        assert_eq!(fail("b"), Some(625));
        assert!(r.failure("a".into(), false).is_none());
        fail("b");
        r.loaded("b".into());
        assert_eq!(fail("b"), Some(625));
    }
}
