//! "Relaunch Mac app" and "Restart Fondation service" (host_app.rs) against a throwaway daemon:
//! temp data directory, replay provider, real listener behind the guard, and a fake launcher
//! that records what it would do. Nothing here quits, kills or opens a real app, and the daemon
//! restart never signals the test process.
// The Mac app routes are Unix only: on Windows they answer 501 (unsupported.rs).
#![cfg(unix)]

mod app_auth;

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::host_app::{DaemonRestart, HostLauncher, RelaunchTimings};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::net::TcpListener;

/// Fake Mac app: a running flag, and a log of every call.
struct FakeLauncher {
    running: AtomicBool,
    /// The app quits when asked (otherwise it "hangs" and has to be killed).
    obeys_quit: bool,
    /// `open` starts the app.
    opens: bool,
    calls: Mutex<Vec<String>>,
}

impl FakeLauncher {
    fn new(running: bool, obeys_quit: bool, opens: bool) -> Arc<Self> {
        Arc::new(Self {
            running: AtomicBool::new(running),
            obeys_quit,
            opens,
            calls: Mutex::new(Vec::new()),
        })
    }

    fn calls(&self) -> Vec<String> {
        self.calls.lock().clone()
    }

    fn log(&self, s: &str) {
        self.calls.lock().push(s.into());
    }
}

impl HostLauncher for FakeLauncher {
    fn app_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }
    fn request_quit(&self) -> Result<(), String> {
        self.log("quit");
        if self.obeys_quit {
            self.running.store(false, Ordering::SeqCst);
            Ok(())
        } else {
            Err("execution error: timed out (-1712)".into())
        }
    }
    fn force_kill(&self) -> Result<(), String> {
        self.log("kill");
        self.running.store(false, Ordering::SeqCst);
        Ok(())
    }
    fn open_app(&self) -> Result<(), String> {
        self.log("open");
        if self.opens {
            self.running.store(true, Ordering::SeqCst);
            Ok(())
        } else {
            Err("LSOpenURLsWithRole() failed".into())
        }
    }
    fn arm_reopen_after_quit(&self) {
        self.log("guard");
    }
    fn restart_daemon(&self, how: DaemonRestart) {
        self.log(&format!("restart:{how:?}"));
    }
}

struct Daemon {
    addr: SocketAddr,
    rt: Arc<FondationRuntime>,
    _dir: tempfile::TempDir,
}

async fn spawn(launcher: Arc<FakeLauncher>, how: DaemonRestart) -> Daemon {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let rt = FondationRuntime::new(id, store, assets, reg, addr.port());
    rt.host_control.set_launcher(launcher);
    rt.host_control.set_daemon_restart(how);
    rt.host_control.set_timings(RelaunchTimings {
        quit_grace: Duration::from_millis(300),
        kill_grace: Duration::from_millis(300),
        open_wait: Duration::from_millis(300),
        poll: Duration::from_millis(20),
        daemon_answer_delay: Duration::from_millis(50),
    });
    rt.host_control.set_cooldown(Duration::from_secs(60));
    let app = build_router(Arc::clone(&rt)).into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    Daemon {
        addr,
        rt,
        _dir: dir,
    }
}

impl Daemon {
    fn url(&self, path: &str) -> String {
        format!("http://{}{path}", self.addr)
    }

    async fn status(&self) -> Value {
        reqwest::get(self.url("/api/host/app"))
            .await
            .unwrap()
            .json()
            .await
            .unwrap()
    }

    async fn relaunch(&self, target: &str) -> (u16, Value, Option<String>) {
        let res = app_auth::http(self.rt.store.data_dir())
            .post(self.url("/api/host/relaunch"))
            .json(&json!({ "target": target }))
            .send()
            .await
            .unwrap();
        let code = res.status().as_u16();
        let retry = res
            .headers()
            .get("retry-after")
            .and_then(|v| v.to_str().ok())
            .map(String::from);
        let body = res.json().await.unwrap_or(Value::Null);
        (code, body, retry)
    }

    /// Polls the status until the relaunch is finished, like the phone does.
    #[cfg(target_os = "macos")]
    async fn finished(&self) -> Value {
        for _ in 0..200 {
            let s = self.status().await;
            let stage = s["relaunch"]["stage"]
                .as_str()
                .unwrap_or_default()
                .to_string();
            if stage == "done" || stage == "failed" {
                return s;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        panic!("relaunch did not finish: {}", self.status().await);
    }
}

#[tokio::test]
async fn status_reports_the_app_state_and_no_relaunch_yet() {
    let fake = FakeLauncher::new(false, true, true);
    let d = spawn(Arc::clone(&fake), DaemonRestart::Launchd).await;
    let s = d.status().await;
    assert_eq!(s["app_running"], json!(false));
    assert_eq!(s["relaunch"], Value::Null);
    assert_eq!(s["daemon_restart_via"], json!("launchd"));
    assert_eq!(s["can_relaunch"], json!(cfg!(target_os = "macos")));
    fake.running.store(true, Ordering::SeqCst);
    assert_eq!(d.status().await["app_running"], json!(true));
    assert!(fake.calls().is_empty(), "a status read has no side effect");
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn app_that_quits_is_reopened_without_a_kill() {
    let fake = FakeLauncher::new(true, true, true);
    let d = spawn(Arc::clone(&fake), DaemonRestart::Launchd).await;
    let (code, body, _) = d.relaunch("app").await;
    assert_eq!(code, 202, "{body}");
    assert_eq!(body["target"], json!("app"));
    let s = d.finished().await;
    assert_eq!(s["relaunch"]["stage"], json!("done"), "{s}");
    assert_eq!(s["relaunch"]["forced"], json!(false));
    assert_eq!(s["app_running"], json!(true));
    // Under launchd the daemon survives the app: no reopen guard.
    assert_eq!(fake.calls(), vec!["quit", "open"]);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn hung_app_is_force_killed_then_reopened() {
    let fake = FakeLauncher::new(true, false, true);
    let d = spawn(Arc::clone(&fake), DaemonRestart::Reexec).await;
    let (code, _, _) = d.relaunch("app").await;
    assert_eq!(code, 202);
    let s = d.finished().await;
    assert_eq!(s["relaunch"]["stage"], json!("done"), "{s}");
    assert_eq!(s["relaunch"]["forced"], json!(true));
    // The app owns this daemon (no LaunchAgent): the guard is armed before the quit.
    assert_eq!(fake.calls(), vec!["guard", "quit", "kill", "open"]);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn closed_app_is_just_opened_and_open_failure_is_reported() {
    let fake = FakeLauncher::new(false, true, false);
    let d = spawn(Arc::clone(&fake), DaemonRestart::Launchd).await;
    assert_eq!(d.relaunch("app").await.0, 202);
    let s = d.finished().await;
    assert_eq!(s["relaunch"]["stage"], json!("failed"), "{s}");
    assert_eq!(
        s["relaunch"]["message"],
        json!("LSOpenURLsWithRole() failed")
    );
    assert_eq!(fake.calls(), vec!["open"]);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn repeat_calls_are_refused_while_busy_and_during_the_cooldown() {
    // A hung app keeps the first relaunch busy for the quit grace.
    let fake = FakeLauncher::new(true, false, true);
    let d = spawn(Arc::clone(&fake), DaemonRestart::Launchd).await;
    d.rt.host_control.set_timings(RelaunchTimings {
        quit_grace: Duration::from_millis(800),
        kill_grace: Duration::from_millis(300),
        open_wait: Duration::from_millis(300),
        poll: Duration::from_millis(20),
        daemon_answer_delay: Duration::from_millis(50),
    });
    assert_eq!(d.relaunch("app").await.0, 202);
    let (code, body, _) = d.relaunch("app").await;
    assert_eq!(code, 409, "{body}");
    assert_eq!(body["error"], json!("in_progress"));
    d.finished().await;
    let (code, body, retry) = d.relaunch("daemon").await;
    assert_eq!(code, 429, "{body}");
    assert_eq!(body["error"], json!("cooldown"));
    let retry: u64 = retry.expect("Retry-After").parse().unwrap();
    assert!((1..=60).contains(&retry), "{retry}");
    // One sequence ran, and the refused daemon restart never reached the launcher.
    assert_eq!(fake.calls(), vec!["quit", "kill", "open"]);
}

#[tokio::test]
async fn daemon_restart_answers_first_then_restarts_through_the_supervisor() {
    for how in [DaemonRestart::Launchd, DaemonRestart::Reexec] {
        let fake = FakeLauncher::new(true, true, true);
        let d = spawn(Arc::clone(&fake), how).await;
        let (code, body, _) = d.relaunch("daemon").await;
        assert_eq!(code, 202, "{body}");
        assert_eq!(body["target"], json!("daemon"));
        let via = serde_json::to_value(how).unwrap();
        assert_eq!(body["restart_via"], via);
        // Answered before the restart: the launcher is called after the answer delay.
        assert!(fake.calls().is_empty(), "restart before the answer");
        for _ in 0..100 {
            if !fake.calls().is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(fake.calls(), vec![format!("restart:{how:?}")]);
        assert_eq!(d.status().await["relaunch"]["stage"], json!("restarting"));
        // The app itself is left alone.
        assert_eq!(d.status().await["app_running"], json!(true));
    }
}

#[tokio::test]
async fn bad_targets_and_foreign_callers_are_refused() {
    let fake = FakeLauncher::new(true, true, true);
    let d = spawn(Arc::clone(&fake), DaemonRestart::Launchd).await;
    let (code, _, _) = d.relaunch("computer").await;
    assert!(code == 400 || code == 422, "{code}");
    // Same guard as every route: a cross-site page and a non-local caller without the API
    // token never reach the launcher.
    let client = reqwest::Client::new();
    let res = client
        .post(d.url("/api/host/relaunch"))
        .header("Origin", "https://evil.example")
        .json(&json!({ "target": "app" }))
        .send()
        .await
        .unwrap();
    assert_eq!(res.status().as_u16(), 403);
    let res = client
        .post(d.url("/api/host/relaunch"))
        .header("X-Forwarded-For", "203.0.113.7")
        .json(&json!({ "target": "daemon" }))
        .send()
        .await
        .unwrap();
    assert_eq!(res.status().as_u16(), 401);
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert!(fake.calls().is_empty(), "{:?}", fake.calls());
    assert_eq!(d.status().await["relaunch"], Value::Null);
}
