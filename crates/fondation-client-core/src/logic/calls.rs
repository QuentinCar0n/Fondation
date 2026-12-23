//! The daemon as the ported logic sees it: one call, one answer.

use std::future::Future;
use std::pin::Pin;

pub type CallFuture<'a> = Pin<Box<dyn Future<Output = Answer> + Send + 'a>>;

/// Status and body. Status 0: the daemon did not answer (the Swift apps use the same mark).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Answer {
    pub status: u16,
    pub body: String,
}

impl Answer {
    pub fn new(status: u16, body: impl Into<String>) -> Self {
        Answer {
            status,
            body: body.into(),
        }
    }

    pub fn none() -> Self {
        Answer::default()
    }

    pub fn ok(&self) -> bool {
        (200..300).contains(&self.status)
    }
}

/// One authenticated request to the daemon the client is attached to.
pub trait DaemonCalls: Send + Sync {
    fn call<'a>(
        &'a self,
        method: &'static str,
        path: String,
        body: Option<String>,
        timeout_ms: u64,
    ) -> CallFuture<'a>;
}

#[cfg(test)]
pub(crate) mod testing {
    use super::*;
    use std::collections::VecDeque;
    use std::sync::Mutex;

    /// Answers written in advance, checked in order. `call` panics on another request.
    pub struct Script {
        steps: Mutex<VecDeque<(String, Answer)>>,
        pub bodies: Mutex<Vec<Option<String>>>,
    }

    impl Script {
        pub fn new<S: Into<String>>(steps: impl IntoIterator<Item = (S, u16, String)>) -> Self {
            Script {
                steps: Mutex::new(
                    steps
                        .into_iter()
                        .map(|(r, status, body)| (r.into(), Answer { status, body }))
                        .collect(),
                ),
                bodies: Mutex::new(vec![]),
            }
        }

        /// Every answer was asked for.
        pub fn done(&self) {
            let left = self.steps.lock().unwrap();
            assert!(left.is_empty(), "not called: {left:?}");
        }
    }

    impl DaemonCalls for Script {
        fn call<'a>(
            &'a self,
            method: &'static str,
            path: String,
            body: Option<String>,
            _timeout_ms: u64,
        ) -> CallFuture<'a> {
            Box::pin(async move {
                let request = format!("{method} {path}");
                let (expected, answer) = self
                    .steps
                    .lock()
                    .unwrap()
                    .pop_front()
                    .unwrap_or_else(|| panic!("unexpected {request}"));
                assert_eq!(request, expected);
                self.bodies.lock().unwrap().push(body);
                tokio::task::yield_now().await;
                answer
            })
        }
    }
}
