//! Provider reports (C3, chat reliability audit): every command a provider event turns into is
//! dispatched through [`CoreRuntime::report`]. A failure is always logged, and a report that ends
//! or opens something is retried with a bounded backoff while the failure is the store's (a
//! locked or busy database).

use std::time::Duration;

use fondation_protocol::{CommandEnvelope, CommandReceipt, OrchestrationCommand};

use crate::CoreRuntime;

/// Delays between attempts of a retried provider report (C3): about 8 s in all, beyond the
/// store's own 5 s busy timeout per attempt.
pub const REPORT_RETRY_DELAYS: [Duration; 5] = [
    Duration::from_millis(250),
    Duration::from_millis(500),
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(4),
];

/// A dispatch failure a retry can fix: the store failed (locked database, I/O), not the
/// orchestrator refusing the command.
pub fn is_transient(error: &str) -> bool {
    let e = error.to_ascii_lowercase();
    e.starts_with("sqlite error")
        || e.starts_with("io error")
        || e.contains("database is locked")
        || e.contains("database is busy")
}

/// Runs `attempt` until it succeeds, fails for good, or `delays` run out. Only transient
/// failures ([`is_transient`]) are retried. `on_error` sees every failure with its attempt
/// number (1-based).
pub async fn retry_transient<T>(
    delays: &[Duration],
    mut attempt: impl FnMut() -> Result<T, String>,
    mut on_error: impl FnMut(usize, &str),
) -> Result<T, String> {
    let mut n = 0;
    loop {
        n += 1;
        match attempt() {
            Ok(v) => return Ok(v),
            Err(e) => {
                on_error(n, &e);
                match delays.get(n - 1) {
                    Some(d) if is_transient(&e) => tokio::time::sleep(*d).await,
                    _ => return Err(e),
                }
            }
        }
    }
}

/// Prefix of an idempotency key, for logs (the rest is an id).
fn key_kind(key: &str) -> &str {
    key.split('_').next().unwrap_or(key)
}

fn report_thread(cmd: &OrchestrationCommand) -> Option<&str> {
    match cmd {
        OrchestrationCommand::ProviderTurnStarted { thread_id, .. }
        | OrchestrationCommand::ProviderTurnCompleted { thread_id, .. }
        | OrchestrationCommand::ProviderTurnFailed { thread_id, .. }
        | OrchestrationCommand::ProviderRequestOpened { thread_id, .. }
        | OrchestrationCommand::ProviderSessionBound { thread_id, .. }
        | OrchestrationCommand::ProviderUsageLimited { thread_id, .. }
        | OrchestrationCommand::CheckpointCaptured { thread_id, .. } => Some(thread_id),
        OrchestrationCommand::ProviderItemUpserted { item } => Some(&item.thread_id),
        _ => None,
    }
}

impl CoreRuntime {
    /// Dispatches a command a provider event produced (C3). Every failure is logged with the
    /// key kind, the thread and the error. With `retry`, a transient failure is retried with
    /// [`REPORT_RETRY_DELAYS`]; the same idempotency key makes a retry after a commit that did
    /// land harmless.
    pub async fn report(
        &self,
        envelope: CommandEnvelope,
        retry: bool,
    ) -> Result<CommandReceipt, String> {
        let delays: &[Duration] = if retry { &REPORT_RETRY_DELAYS } else { &[] };
        let key = envelope.idempotency_key.clone();
        let thread_id = report_thread(&envelope.command)
            .unwrap_or_default()
            .to_string();
        retry_transient(
            delays,
            || self.dispatch(envelope.clone()),
            |attempt, e| {
                if is_transient(e) {
                    tracing::warn!(
                        kind = key_kind(&key),
                        thread_id = %thread_id,
                        attempt,
                        retry,
                        error = %e,
                        "provider_report_dispatch_failed"
                    );
                } else {
                    // The orchestrator refused it (a stale run, a stopped turn): expected now
                    // and then, never retried.
                    tracing::info!(
                        kind = key_kind(&key),
                        thread_id = %thread_id,
                        error = %e,
                        "provider_report_refused"
                    );
                }
            },
        )
        .await
    }
}
