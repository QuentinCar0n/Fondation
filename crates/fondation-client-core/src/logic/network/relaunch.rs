//! "Relaunch Mac app" and "Restart Fondation service" from another device
//! (`HostRelaunchFlow.swift`). The app makes the calls and keeps the time.

use crate::logic::machine_words::{machine_word, words};
use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde_json::json;

use crate::logic::plan::{CallPlan, read};
use crate::logic::swift;

const POLL_MS: u64 = 750;
const LIMIT_MS: i64 = 60_000;

/// `GET /api/host/app`: whether the app runs on the machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HostAppStatus {
    pub app_running: bool,
    pub keep_reachable: bool,
    /// False with an older machine, which has no relaunch.
    pub can_relaunch: bool,
    /// "launchd" or "reexec".
    pub daemon_restart_via: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RelaunchTarget {
    App,
    Daemon,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum RelaunchStep {
    Idle,
    Requesting,
    Quitting,
    ForceKilling,
    Opening,
    WaitingForApp,
    RestartingService,
    /// The daemon went away, which a restart does: waiting for it.
    Reconnecting,
    Done {
        /// The app had to be killed.
        forced: bool,
    },
    Failed {
        text: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RelaunchView {
    pub target: RelaunchTarget,
    pub step: RelaunchStep,
    /// Seconds since the start.
    pub elapsed_s: u32,
    pub running: bool,
    /// Ask `status_plan` again after this time; none when it is over.
    pub poll_after_ms: Option<u64>,
    /// The daemon came back after it went away: connect again now. True once.
    pub reconnect: bool,
}

struct Flow {
    target: RelaunchTarget,
    step: RelaunchStep,
    id: Option<u64>,
    started_ms: i64,
    elapsed_s: u32,
    went_away: bool,
    status: Option<HostAppStatus>,
}

#[derive(uniffi::Object)]
pub struct HostRelaunch {
    inner: Mutex<Flow>,
}

#[derive(Deserialize)]
struct Wire {
    app_running: Option<bool>,
    keep_reachable: Option<bool>,
    can_relaunch: Option<bool>,
    daemon_restart_via: Option<String>,
    relaunch: Option<Record>,
}

/// The last relaunch the daemon ran.
#[derive(Deserialize)]
struct Record {
    id: u64,
    stage: String,
    forced: bool,
    message: Option<String>,
}

fn refusal(status: u16, body: &str) -> String {
    let o = swift::json_object(body).unwrap_or_default();
    if let Some(text) = swift::str_of(&o, "message").filter(|m| !m.is_empty()) {
        return text.into();
    }
    match status {
        404 | 405 => {
            words("This Mac's Fondation is too old to relaunch remotely. Update it first.")
        }
        401 | 403 => words("This device is not allowed to control the Mac."),
        409 => "A relaunch is already under way.".into(),
        429 => "Fondation was relaunched a moment ago. Try again shortly.".into(),
        _ if body.is_empty() => format!(
            "The {mac} refused the relaunch ({status}).",
            mac = machine_word(None)
        ),
        _ => body.into(),
    }
}

impl Flow {
    fn is_running(&self) -> bool {
        !matches!(
            self.step,
            RelaunchStep::Idle | RelaunchStep::Done { .. } | RelaunchStep::Failed { .. }
        )
    }

    fn fail(&mut self, app: &str, daemon: &str) {
        let text = match self.target {
            RelaunchTarget::App => app,
            RelaunchTarget::Daemon => daemon,
        };
        self.step = RelaunchStep::Failed { text: text.into() };
    }

    fn first_step(&self) -> RelaunchStep {
        match self.target {
            RelaunchTarget::App => RelaunchStep::Quitting,
            RelaunchTarget::Daemon => RelaunchStep::RestartingService,
        }
    }

    fn view(&self, reconnect: bool) -> RelaunchView {
        let running = self.is_running();
        let polls = running && self.step != RelaunchStep::Requesting;
        RelaunchView {
            target: self.target,
            step: self.step.clone(),
            elapsed_s: self.elapsed_s,
            running,
            poll_after_ms: polls.then_some(POLL_MS),
            reconnect,
        }
    }

    /// Reads one answer of the status. True: the daemon is back, connect again.
    fn follow(&mut self, answer: Option<Wire>) -> bool {
        let Some(wire) = answer else {
            self.went_away = true;
            self.step = RelaunchStep::Reconnecting;
            return false;
        };
        let record = wire.relaunch;
        let app_running = wire.app_running.unwrap_or(false);
        // Without an id of ours, any record counts.
        if let Some(r) = record.filter(|r| self.id.is_none_or(|id| r.id == id)) {
            match r.stage.as_str() {
                "done" => {
                    self.step = RelaunchStep::Done { forced: r.forced };
                    return self.went_away;
                }
                "failed" => match r.message {
                    Some(text) => self.step = RelaunchStep::Failed { text },
                    None => self.fail(
                        &words("Fondation did not restart on the Mac."),
                        "The service did not restart.",
                    ),
                },
                "force_killing" => self.step = RelaunchStep::ForceKilling,
                "opening" => self.step = RelaunchStep::Opening,
                "waiting" => self.step = RelaunchStep::WaitingForApp,
                "restarting" => self.step = RelaunchStep::RestartingService,
                _ => self.step = self.first_step(),
            }
            return false;
        }
        // A fresh daemon, with no record of ours: the old one stopped.
        if self.target == RelaunchTarget::Daemon || (self.went_away && app_running) {
            self.step = RelaunchStep::Done { forced: false };
            return true;
        }
        if self.went_away {
            self.step = RelaunchStep::WaitingForApp;
        }
        false
    }
}

impl HostRelaunch {
    fn lock(&self) -> MutexGuard<'_, Flow> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl HostRelaunch {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(Flow {
                target: RelaunchTarget::App,
                step: RelaunchStep::Idle,
                id: None,
                started_ms: 0,
                elapsed_s: 0,
                went_away: false,
                status: None,
            }),
        })
    }

    /// Reads the state of the machine, and follows a relaunch. 6 s at most.
    pub fn status_plan(&self) -> CallPlan {
        CallPlan::get("/api/host/app").seconds(6)
    }

    /// Starts a relaunch. Its answer goes to `requested`.
    pub fn start(&self, target: RelaunchTarget) -> CallPlan {
        let mut f = self.lock();
        f.target = target;
        f.step = RelaunchStep::Requesting;
        f.id = None;
        f.elapsed_s = 0;
        f.went_away = false;
        let target = match target {
            RelaunchTarget::App => "app",
            RelaunchTarget::Daemon => "daemon",
        };
        CallPlan::post("/api/host/relaunch", json!({ "target": target }))
    }

    /// `now_ms`: a clock that never goes back.
    pub fn requested(&self, status: u16, body: String, now_ms: i64) -> RelaunchView {
        let mut f = self.lock();
        f.started_ms = now_ms;
        match status {
            202 => {
                let o = swift::json_object(&body).unwrap_or_default();
                f.id = o.get("id").and_then(serde_json::Value::as_u64);
                f.step = f.first_step();
            }
            0 => {
                let text = words("Can't reach the Mac. Check that it is awake and online.");
                f.fail(&text, &text);
            }
            _ => {
                let text = refusal(status, &body);
                f.fail(&text, &text);
            }
        }
        f.view(false)
    }

    /// An answer of `status_plan`, during a relaunch or not.
    pub fn status_read(&self, status: u16, body: String, now_ms: i64) -> RelaunchView {
        let mut f = self.lock();
        let answer: Option<Wire> = (status == 200).then(|| read(&body).ok()).flatten();
        let known = answer.as_ref().map(|w| HostAppStatus {
            app_running: w.app_running.unwrap_or(false),
            keep_reachable: w.keep_reachable.unwrap_or(false),
            can_relaunch: w.can_relaunch.unwrap_or(false),
            daemon_restart_via: w.daemon_restart_via.clone(),
        });
        if !f.is_running() {
            f.status = known;
            return f.view(false);
        }
        if f.step == RelaunchStep::Requesting {
            return f.view(false);
        }
        // During a restart the last state known stays.
        f.status = known.or(f.status.take());
        let since = (now_ms - f.started_ms).max(0);
        f.elapsed_s = (since / 1_000) as u32;
        let reconnect = f.follow(answer);
        if f.is_running() && since >= LIMIT_MS {
            f.fail(
                &words("Fondation did not come back on the Mac in time."),
                &words("The service did not come back in time. Check the Mac."),
            );
        }
        f.view(reconnect)
    }

    /// The last state read; none when the machine does not answer.
    pub fn host_status(&self) -> Option<HostAppStatus> {
        self.lock().status.clone()
    }

    /// The screen goes, or starts over.
    pub fn reset(&self) {
        let mut f = self.lock();
        f.step = RelaunchStep::Idle;
        f.elapsed_s = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn status(app: bool, relaunch: Value) -> Option<Value> {
        Some(
            json!({"app_running": app, "keep_reachable": true, "can_relaunch": true,
            "daemon_restart_via": "launchd", "relaunch": relaunch}),
        )
    }
    fn stage(id: u64, stage: &str, forced: bool) -> Value {
        json!({"id": id, "target": "app", "stage": stage, "forced": forced})
    }

    /// Plays the answers, one a second. Gives the last view and how often to connect again.
    fn run(target: RelaunchTarget, id: u64, answers: Vec<Option<Value>>) -> (RelaunchView, u32) {
        let f = HostRelaunch::new();
        f.start(target);
        let accepted = json!({"accepted": true, "id": id}).to_string();
        let mut view = f.requested(202, accepted, 0);
        let mut again = 0;
        for (i, a) in answers.into_iter().enumerate() {
            assert!(view.running && view.poll_after_ms == Some(750));
            let (status, body) = a.map_or((0, String::new()), |b| (200, b.to_string()));
            view = f.status_read(status, body, (i as i64 + 1) * 1_000);
            again += u32::from(view.reconnect);
        }
        (view, again)
    }

    #[test]
    fn decodes_status_and_tolerates_older_daemons() {
        let f = HostRelaunch::new();
        f.status_read(
            200,
            r#"{"app_running":true,"keep_reachable":false}"#.into(),
            0,
        );
        let old = f.host_status().unwrap();
        assert!(old.app_running && !old.can_relaunch);
        f.status_read(200, status(false, Value::Null).unwrap().to_string(), 0);
        let closed = f.host_status().unwrap();
        assert!(!closed.app_running);
        assert_eq!(closed.daemon_restart_via.as_deref(), Some("launchd"));
        // Unknown is not "not running".
        f.status_read(0, String::new(), 0);
        assert_eq!(f.host_status(), None);
    }

    #[test]
    fn app_relaunch_follows_the_stages_to_done() {
        let (view, again) = run(
            RelaunchTarget::App,
            7,
            vec![
                status(true, stage(7, "quitting", false)),
                status(false, stage(7, "force_killing", true)),
                status(false, stage(7, "opening", true)),
                status(true, stage(7, "done", true)),
            ],
        );
        assert_eq!(view.step, RelaunchStep::Done { forced: true });
        assert_eq!(
            (view.running, view.poll_after_ms, view.elapsed_s),
            (false, None, 4)
        );
        assert_eq!(again, 0, "the daemon never went away");
    }

    #[test]
    fn app_that_owned_the_daemon_comes_back_with_a_fresh_daemon() {
        let (view, again) = run(
            RelaunchTarget::App,
            1,
            vec![
                status(true, stage(1, "quitting", false)),
                None,
                None,
                status(false, Value::Null),
                status(true, Value::Null),
            ],
        );
        assert_eq!(
            (view.step, again),
            (RelaunchStep::Done { forced: false }, 1)
        );
    }

    #[test]
    fn failed_relaunch_shows_the_daemon_message() {
        let mut failed = stage(2, "failed", false);
        let (view, _) = run(RelaunchTarget::App, 2, vec![status(false, failed.clone())]);
        let text = "Fondation did not restart on the Mac.".to_string();
        assert_eq!(view.step, RelaunchStep::Failed { text });
        failed["message"] = json!("Fondation did not open on the Mac.");
        let (view, _) = run(RelaunchTarget::App, 2, vec![status(false, failed)]);
        let text = "Fondation did not open on the Mac.".to_string();
        assert_eq!(view.step, RelaunchStep::Failed { text });
    }

    #[test]
    fn daemon_restart_waits_for_a_fresh_daemon_then_reconnects() {
        let (view, again) = run(
            RelaunchTarget::Daemon,
            4,
            vec![
                status(true, stage(4, "restarting", false)),
                None,
                None,
                status(true, Value::Null),
            ],
        );
        assert_eq!(
            (view.step, again),
            (RelaunchStep::Done { forced: false }, 1)
        );
    }

    #[test]
    fn refusals_are_readable() {
        let f = HostRelaunch::new();
        let refused = |status, body: &str| {
            f.start(RelaunchTarget::Daemon);
            match f.requested(status, body.into(), 0).step {
                RelaunchStep::Failed { text } => text,
                other => panic!("{other:?}"),
            }
        };
        assert_eq!(refused(429, r#"{"message":"Wait 12 s."}"#), "Wait 12 s.");
        assert!(refused(429, "{}").starts_with("Fondation was relaunched a moment ago."));
        assert!(refused(404, "{}").contains("too old to relaunch remotely"));
        assert!(refused(0, "").starts_with("Can't reach the Mac."));
        assert_eq!(refused(500, ""), "The Mac refused the relaunch (500).");
        assert_eq!(refused(500, "boom"), "boom");
    }

    #[test]
    fn gives_up_when_the_daemon_never_comes_back() {
        let (view, _) = run(RelaunchTarget::Daemon, 5, vec![None; 59]);
        assert_eq!(view.step, RelaunchStep::Reconnecting);
        let (view, _) = run(RelaunchTarget::Daemon, 5, vec![None; 60]);
        let text = "The service did not come back in time. Check the Mac.".to_string();
        assert_eq!(view.step, RelaunchStep::Failed { text });
    }
}
