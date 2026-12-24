//! "Start Fondation on <machine>" from another device (`HostLaunchFlow.swift`). The daemon of the
//! machine answers while its app is closed; the flow reaches it, asks it to open the app, and
//! waits for it.

use crate::logic::machine_words::words;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::client::{ConnectionState, FondationClient, lock};
use crate::logic::calls::DaemonCalls;
use crate::logic::fields::Fields;
use crate::logic::swift;

const REACH_CHECKS: u32 = 50;
const REACH_EVERY: Duration = Duration::from_millis(500);
const APP_CHECKS: u32 = 40;
const APP_EVERY: Duration = Duration::from_millis(750);

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum HostLaunchStep {
    /// The link to the machine.
    Reaching,
    Opening,
    WaitingForApp,
    Done,
    /// Asleep, off, or not kept reachable.
    Unreachable,
    Failed {
        message: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct HostAppState {
    pub app_running: bool,
    /// The machine answers when its app is closed.
    pub keep_reachable: bool,
}

#[uniffi::export(with_foreign)]
pub trait HostLaunchObserver: Send + Sync {
    /// `elapsed_s`: seconds in this step.
    fn on_step(&self, step: HostLaunchStep, elapsed_s: u32);
}

async fn status(c: &dyn DaemonCalls) -> Option<HostAppState> {
    let answer = c.call("GET", "/api/host/app".into(), None, 8_000).await;
    let o = swift::json_object(&answer.body).filter(|_| answer.status == 200)?;
    Some(HostAppState {
        app_running: Fields(&o).flag("app_running").unwrap_or(false),
        keep_reachable: Fields(&o).flag("keep_reachable").unwrap_or(false),
    })
}

/// `online`: the link is up. The app opens the link before, and again when `reach` asks.
async fn run(
    c: &dyn DaemonCalls,
    online: impl Fn() -> bool,
    say: impl Fn(HostLaunchStep, u32),
) -> HostLaunchStep {
    let failed = |message: &str| HostLaunchStep::Failed {
        message: message.into(),
    };
    say(HostLaunchStep::Reaching, 0);
    let mut checks = 0;
    while !online() {
        if checks == REACH_CHECKS {
            return HostLaunchStep::Unreachable;
        }
        tokio::time::sleep(REACH_EVERY).await;
        checks += 1;
        say(HostLaunchStep::Reaching, checks / 2);
    }
    match status(c).await {
        None => {
            return failed(&words(
                "This Mac's Fondation is too old to be started remotely.",
            ));
        }
        Some(s) if s.app_running => return HostLaunchStep::Done,
        Some(_) => {}
    }
    say(HostLaunchStep::Opening, 0);
    let answer = c
        .call("POST", "/api/host/app/open".into(), None, 15_000)
        .await;
    match answer.status {
        200 => {}
        0 => return failed(&words("The Mac did not answer.")),
        _ if answer.body.is_empty() => return failed("Could not open Fondation."),
        _ => return failed(&answer.body),
    }
    say(HostLaunchStep::WaitingForApp, 0);
    for i in 1..=APP_CHECKS {
        tokio::time::sleep(APP_EVERY).await;
        say(HostLaunchStep::WaitingForApp, i * 3 / 4);
        if status(c).await.is_some_and(|s| s.app_running) {
            return HostLaunchStep::Done;
        }
    }
    failed(&words("Fondation did not open on the Mac."))
}

#[uniffi::export]
impl FondationClient {
    /// Whether the app of the machine runs; nothing is changed there. `None`: no answer.
    pub async fn host_app_state(self: Arc<Self>) -> Option<HostAppState> {
        let c = Arc::clone(&self);
        self.run(async move { Ok(status(c.as_ref()).await) })
            .await
            .ok()?
    }

    /// Starts the app of the machine this client is attached to, or is being attached to: attach
    /// first, and attach again when the link fails, as long as the step is `Reaching`. Gives the
    /// last step, which is also told to the observer. Cancelling the call stops the flow; the
    /// machine may still open its app.
    pub async fn launch_host_app(
        self: Arc<Self>,
        observer: Arc<dyn HostLaunchObserver>,
    ) -> HostLaunchStep {
        let last = Arc::new(Mutex::new(None));
        let (c, told) = (Arc::clone(&self), Arc::clone(&observer));
        let done = self
            .run(async move {
                let online = || c.connection_state() == ConnectionState::Online;
                let say = |step: HostLaunchStep, elapsed: u32| {
                    let now = Some((step.clone(), elapsed));
                    let mut last = lock(&last);
                    if *last != now {
                        *last = now;
                        told.on_step(step, elapsed);
                    }
                };
                Ok(run(c.as_ref(), online, say).await)
            })
            .await;
        let step = done.unwrap_or(HostLaunchStep::Unreachable);
        observer.on_step(step.clone(), 0);
        step
    }
}

/// Written from `HostLaunchFlow.swift`.
#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;
    use std::sync::atomic::{AtomicU32, Ordering::SeqCst};

    const STATUS: &str = "GET /api/host/app";
    const OPEN: &str = "POST /api/host/app/open";
    const CLOSED: &str = r#"{"app_running":false,"keep_reachable":true}"#;
    const RUNS: &str = r#"{"app_running":true}"#;

    async fn go(online_after: u32, steps: &[(&str, u16, &str)]) -> (HostLaunchStep, Vec<String>) {
        let s = Script::new(
            steps
                .iter()
                .map(|(r, c, b)| (r.to_string(), *c, b.to_string())),
        );
        let said = Mutex::new(vec![]);
        let looks = AtomicU32::new(0);
        let step = run(
            &s,
            || looks.fetch_add(1, SeqCst) >= online_after,
            |step, t| said.lock().unwrap().push(format!("{step:?} {t}")),
        )
        .await;
        s.done();
        (step, said.into_inner().unwrap())
    }

    #[tokio::test(start_paused = true)]
    async fn opens_the_app_and_waits_for_it() {
        let (step, said) = go(
            2,
            &[
                (STATUS, 200, CLOSED),
                (OPEN, 200, ""),
                (STATUS, 200, CLOSED),
                (STATUS, 200, RUNS),
            ],
        )
        .await;
        assert_eq!(step, HostLaunchStep::Done);
        assert_eq!(
            said,
            [
                "Reaching 0",
                "Reaching 0",
                "Reaching 1",
                "Opening 0",
                "WaitingForApp 0",
                "WaitingForApp 0",
                "WaitingForApp 1"
            ]
        );
        assert_eq!(go(0, &[(STATUS, 200, RUNS)]).await.0, HostLaunchStep::Done);
    }

    #[tokio::test(start_paused = true)]
    async fn says_why_it_cannot() {
        let failed = |m: &str| HostLaunchStep::Failed { message: m.into() };
        let (step, said) = go(999, &[]).await;
        assert_eq!(step, HostLaunchStep::Unreachable);
        assert_eq!(said.last().unwrap(), "Reaching 25");
        assert_eq!(
            go(0, &[(STATUS, 404, "")]).await.0,
            failed("This Mac's Fondation is too old to be started remotely.")
        );
        for (code, body, text) in [
            (0, "", "The Mac did not answer."),
            (500, "", "Could not open Fondation."),
            (500, "busy", "busy"),
        ] {
            let steps = [(STATUS, 200, CLOSED), (OPEN, code, body)];
            assert_eq!(go(0, &steps).await.0, failed(text));
        }
        let mut never = vec![(STATUS, 200, CLOSED), (OPEN, 200, "")];
        never.extend([(STATUS, 0, ""); 40]);
        assert_eq!(
            go(0, &never).await.0,
            failed("Fondation did not open on the Mac.")
        );
    }
}
