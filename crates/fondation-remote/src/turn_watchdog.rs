//! First-event watchdog of a provider turn.
//!
//! A turn whose agent process started but never sends anything back (stuck on a login prompt,
//! a session it cannot resume, a dead API connection) used to leave the thread on "Working"
//! forever. When no progress event arrives within the limit after spawn, the turn fails with a
//! reason the timeline shows as its failure row, and the agent process is stopped.
//!
//! Session binding and "turn started" do not count as progress: a CLI that binds its session and
//! then hangs is exactly the case to catch. Any item, request, output, usage limit or end does.
//!
//! A user hook is not a hang (pilot 2026-12-16: a 105 s SessionStart hook failed a turn that
//! answered at 120 s). While the CLI reports a running hook the watchdog waits, up to
//! [`HOOK_GRACE`], and the limit starts again from the hook's end.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use parking_lot::Mutex;
use tokio::time::Instant;

use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState};
use fondation_providers::ProviderEvent;

use crate::FondationRuntime;

/// Default limit for the first progress event of a turn.
pub const DEFAULT_FIRST_EVENT_TIMEOUT: Duration = Duration::from_secs(60);

/// First-event limit of ACP agents (OpenCode, Gemini CLI…): they start their MCP servers and may
/// retry their model before the first update, which can take more than a minute.
pub const ACP_FIRST_EVENT_TIMEOUT: Duration = Duration::from_secs(180);

/// Longest wait for a running hook. Claude Code stops a command hook after 600 s by default.
pub const HOOK_GRACE: Duration = Duration::from_secs(660);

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

/// Progress of one turn, shared by the event feeder and the watchdog.
#[derive(Clone)]
pub struct Progress(Arc<ProgressInner>);

struct ProgressInner {
    seen: AtomicBool,
    /// Since when a hook runs, `None` when none does.
    hook_since: Mutex<Option<Instant>>,
    /// Last hook start or end: the limit counts from there.
    last_hook_change: Mutex<Option<Instant>>,
}

impl Default for Progress {
    fn default() -> Self {
        Self(Arc::new(ProgressInner {
            seen: AtomicBool::new(false),
            hook_since: Mutex::new(None),
            last_hook_change: Mutex::new(None),
        }))
    }
}

impl Progress {
    pub fn observe(&self, ev: &ProviderEvent) {
        if let ProviderEvent::ExtensionStatus { key, text, .. } = ev
            && key == fondation_providers::claude_hooks::HOOK_STATUS_KEY
        {
            let now = Instant::now();
            *self.0.last_hook_change.lock() = Some(now);
            let mut since = self.0.hook_since.lock();
            if text.is_empty() {
                *since = None;
            } else if since.is_none() {
                *since = Some(now);
            }
            return;
        }
        if counts_as_progress(ev) {
            self.0.seen.store(true, Ordering::Release);
        }
    }

    fn seen(&self) -> bool {
        self.0.seen.load(Ordering::Acquire)
    }

    /// When the watchdog may fire, given the turn started at `start`: `None` once the turn made
    /// progress. A running hook pushes it past `now`, up to [`HOOK_GRACE`] after the hook began.
    fn deadline(&self, start: Instant, limit: Duration, now: Instant) -> Option<Instant> {
        if self.seen() {
            return None;
        }
        if let Some(since) = *self.0.hook_since.lock() {
            let hook_end = since + HOOK_GRACE;
            if now < hook_end {
                return Some((now + limit).min(hook_end));
            }
            return Some(hook_end);
        }
        let from = (*self.0.last_hook_change.lock())
            .unwrap_or(start)
            .max(start);
        Some(from + limit)
    }

    /// Waits until the turn made progress (`false`) or stayed silent past the limit (`true`).
    pub async fn wait_silent(&self, limit: Duration) -> bool {
        let start = Instant::now();
        loop {
            let now = Instant::now();
            match self.deadline(start, limit, now) {
                None => return false,
                Some(d) if d <= now => return true,
                Some(d) => tokio::time::sleep_until(d).await,
            }
        }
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
    let mut limit = first_event_timeout()?;
    // ACP agents get a longer budget unless the limit was set explicitly.
    if std::env::var_os("FONDATION_FIRST_EVENT_TIMEOUT_SECS").is_none()
        && rt
            .providers
            .get(provider_instance_id)
            .is_some_and(|a| a.driver_kind() == "acp")
    {
        limit = limit.max(ACP_FIRST_EVENT_TIMEOUT);
    }
    let rt = Arc::clone(rt);
    let progress = progress.clone();
    let (thread_id, run_id, provider) = (
        thread_id.to_string(),
        run_id.to_string(),
        provider_instance_id.to_string(),
    );
    Some(tokio::spawn(async move {
        if !progress.wait_silent(limit).await {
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
        let _ = rt
            .report(
                CommandEnvelope {
                    idempotency_key: format!("noout_{run_id}"),
                    command: OrchestrationCommand::ProviderTurnFailed {
                        thread_id: thread_id.clone(),
                        run_id,
                        code: NO_OUTPUT_CODE.into(),
                        message: no_output_message(&label, limit),
                        detail: None,
                    },
                },
                true,
            )
            .await;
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

    fn hook_status(text: &str) -> ProviderEvent {
        ProviderEvent::ExtensionStatus {
            thread_id: "t".into(),
            key: fondation_providers::claude_hooks::HOOK_STATUS_KEY.into(),
            text: text.into(),
        }
    }

    /// Pilot 2026-12-16: a 105 s SessionStart hook, then the reply at 120 s, limit 60 s.
    #[tokio::test(start_paused = true)]
    async fn a_slow_hook_does_not_trip_the_watchdog() {
        let p = Progress::default();
        let limit = Duration::from_secs(60);
        let feeder = p.clone();
        let script = tokio::spawn(async move {
            feeder.observe(&hook_status("Running SessionStart hook"));
            tokio::time::sleep(Duration::from_secs(105)).await;
            feeder.observe(&hook_status(""));
            tokio::time::sleep(Duration::from_secs(15)).await;
            feeder.observe(&ProviderEvent::TurnCompleted {
                thread_id: "t".into(),
                run_id: "r".into(),
            });
        });
        assert!(
            !p.wait_silent(limit).await,
            "the hook must not count as silence"
        );
        script.await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn silence_after_a_hook_still_fires_one_limit_later() {
        let p = Progress::default();
        let limit = Duration::from_secs(60);
        let feeder = p.clone();
        tokio::spawn(async move {
            feeder.observe(&hook_status("Running SessionStart hook"));
            tokio::time::sleep(Duration::from_secs(30)).await;
            feeder.observe(&hook_status(""));
        });
        let start = Instant::now();
        assert!(p.wait_silent(limit).await);
        assert_eq!(start.elapsed(), Duration::from_secs(90));
    }

    #[tokio::test(start_paused = true)]
    async fn a_hook_that_never_ends_fires_after_the_grace() {
        let p = Progress::default();
        p.observe(&hook_status("Running SessionStart hook"));
        let start = Instant::now();
        assert!(p.wait_silent(Duration::from_secs(60)).await);
        assert_eq!(start.elapsed(), HOOK_GRACE);
    }

    #[tokio::test(start_paused = true)]
    async fn a_silent_turn_fires_at_the_limit() {
        let p = Progress::default();
        let start = Instant::now();
        assert!(p.wait_silent(Duration::from_secs(60)).await);
        assert_eq!(start.elapsed(), Duration::from_secs(60));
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
