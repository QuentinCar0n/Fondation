//! First-event watchdog of a provider turn.
//!
//! A turn whose agent process started but never sends anything back (stuck on a login prompt,
//! a session it cannot resume, a dead API connection) used to leave the thread on "Working"
//! forever. When no progress event arrives within the limit after spawn, the turn fails with a
//! reason the timeline shows as its failure row, and the agent process is stopped.
//!
//! Session binding and "turn started" do not count as progress: a CLI that binds its session and
//! then hangs is exactly the case to catch. Any item, request, output, usage limit or end does.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState};
use fondation_providers::ProviderEvent;

use crate::FondationRuntime;

/// Default limit for the first progress event of a turn.
pub const DEFAULT_FIRST_EVENT_TIMEOUT: Duration = Duration::from_secs(60);

/// Failure code of a turn stopped by the watchdog.
pub const NO_OUTPUT_CODE: &str = "provider_no_output";

/// Limit for the first progress event: `FONDATION_FIRST_EVENT_TIMEOUT_SECS` (0 turns the
/// watchdog off), else [`DEFAULT_FIRST_EVENT_TIMEOUT`].
pub fn first_event_timeout() -> Option<Duration> {
    limit_from(
        std::env::var("FONDATION_FIRST_EVENT_TIMEOUT_SECS")
            .ok()
            .as_deref(),
    )
}

fn limit_from(var: Option<&str>) -> Option<Duration> {
    match var.and_then(|v| v.trim().parse::<u64>().ok()) {
        Some(0) => None,
        Some(secs) => Some(Duration::from_secs(secs)),
        None => Some(DEFAULT_FIRST_EVENT_TIMEOUT),
    }
}

/// The event shows the agent is working on the turn.
pub fn counts_as_progress(ev: &ProviderEvent) -> bool {
    !matches!(
        ev,
        ProviderEvent::SessionBound { .. }
            | ProviderEvent::TurnStarted { .. }
            | ProviderEvent::ExtensionStatus { .. }
    )
}

/// `run_id` is still the thread's live turn, waiting on its provider.
pub fn run_is_waiting(state: &RunState, run_id: &str) -> bool {
    match state {
        RunState::Starting { run_id: r, .. } | RunState::Running { run_id: r, .. } => r == run_id,
        _ => false,
    }
}

/// Message of the failure row.
pub fn no_output_message(provider_label: &str, limit: Duration) -> String {
    format!(
        "No response from {provider_label} {}s after the turn started. The agent process started but sent nothing back, so the turn was stopped. Send the message again to retry, or check that {provider_label} is signed in.",
        limit.as_secs()
    )
}

/// Progress flag shared by the event feeder and the watchdog of one turn.
#[derive(Clone, Default)]
pub struct Progress(Arc<AtomicBool>);

impl Progress {
    pub fn observe(&self, ev: &ProviderEvent) {
        if counts_as_progress(ev) {
            self.0.store(true, Ordering::Release);
        }
    }

    fn seen(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

/// Starts the watchdog of `run_id`. Abort the handle once the turn returns.
pub fn spawn(
    rt: &Arc<FondationRuntime>,
    progress: &Progress,
    thread_id: &str,
    run_id: &str,
    provider_instance_id: &str,
) -> Option<tokio::task::JoinHandle<()>> {
    let limit = first_event_timeout()?;
    let rt = Arc::clone(rt);
    let progress = progress.clone();
    let (thread_id, run_id, provider) = (
        thread_id.to_string(),
        run_id.to_string(),
        provider_instance_id.to_string(),
    );
    Some(tokio::spawn(async move {
        tokio::time::sleep(limit).await;
        if progress.seen() {
            return;
        }
        let waiting = rt
            .store
            .load_orchestrator_state()
            .ok()
            .and_then(|st| st.threads.get(&thread_id).map(|t| t.run_state.clone()))
            .is_some_and(|s| run_is_waiting(&s, &run_id));
        if !waiting {
            return;
        }
        // The account's own name ("Claude SKA"), else the adapter's, else the instance id.
        let label = rt
            .store
            .list_provider_configs()
            .ok()
            .and_then(|cs| cs.into_iter().find(|c| c.instance_id == provider))
            .map(|c| c.label)
            .filter(|l| !l.trim().is_empty())
            .or_else(|| rt.providers.get(&provider).map(|a| a.label().to_string()))
            .unwrap_or_else(|| provider.clone());
        tracing::warn!(
            thread_id = %thread_id,
            run_id = %run_id,
            provider = %provider,
            timeout_s = limit.as_secs(),
            "provider_turn_no_output"
        );
        // Failed first: the exit that follows the stop is then a stale report, not a 2nd row.
        let _ = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("noout_{run_id}"),
            command: OrchestrationCommand::ProviderTurnFailed {
                thread_id: thread_id.clone(),
                run_id,
                code: NO_OUTPUT_CODE.into(),
                message: no_output_message(&label, limit),
                detail: None,
            },
        });
        if let Some(a) = rt.providers.get(&provider) {
            let _ = a.cancel_turn(&thread_id).await;
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limit_defaults_to_sixty_seconds_and_zero_turns_it_off() {
        assert_eq!(limit_from(None), Some(Duration::from_secs(60)));
        assert_eq!(limit_from(Some("junk")), Some(Duration::from_secs(60)));
        assert_eq!(limit_from(Some("5")), Some(Duration::from_secs(5)));
        assert_eq!(limit_from(Some("0")), None);
    }

    #[test]
    fn session_binding_alone_is_not_progress() {
        let p = Progress::default();
        p.observe(&ProviderEvent::SessionBound {
            thread_id: "t".into(),
            session_id: "s".into(),
        });
        p.observe(&ProviderEvent::TurnStarted {
            thread_id: "t".into(),
            run_id: "r".into(),
        });
        assert!(!p.seen());
        p.observe(&ProviderEvent::TurnCompleted {
            thread_id: "t".into(),
            run_id: "r".into(),
        });
        assert!(p.seen());
    }

    #[test]
    fn only_the_live_run_is_failed() {
        let running = RunState::Running {
            run_id: "r1".into(),
            started_at_ms: 0,
            pending_steers: vec![],
        };
        assert!(run_is_waiting(&running, "r1"));
        assert!(!run_is_waiting(&running, "r0"));
        assert!(!run_is_waiting(&RunState::Idle, "r1"));
    }
}
