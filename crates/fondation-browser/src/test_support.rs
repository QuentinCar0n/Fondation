//! Tests only (feature `test-support`, turned on by dev-dependencies): the browser of a test, and
//! its time limit.

use std::future::Future;
use std::time::Duration;

use fondation_platform::test_support::{OnCi, skip};

use crate::{BrowserExecutable, find_browser};

/// The browser of this host, or `None` once the test has said why it is skipped. The runners of
/// the CI have one: there a missing browser is a failure.
#[track_caller]
pub fn browser_or_skip() -> Option<BrowserExecutable> {
    let found = find_browser();
    match &found {
        None => skip(OnCi::Has, "no Chrome, Edge or Chromium on this machine"),
        #[cfg(windows)]
        Some(exe)
            if exe.kind == "edge" && fondation_platform::service::check_this_account().is_err() =>
        {
            skip(OnCi::Has, "Edge does not start for a service account");
            return None;
        }
        Some(_) => {}
    }
    found
}

/// Runs `test`, which fails after `limit` instead of holding the whole run.
pub async fn within<T>(limit: Duration, what: &str, test: impl Future<Output = T>) -> T {
    match tokio::time::timeout(limit, test).await {
        Ok(done) => done,
        Err(_) => panic!(
            "{what} did not end within {} s: the browser of this machine hangs",
            limit.as_secs()
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    #[should_panic(expected = "did not end within")]
    async fn a_test_that_hangs_fails() {
        within(
            Duration::from_millis(20),
            "it",
            std::future::pending::<()>(),
        )
        .await;
    }
}
