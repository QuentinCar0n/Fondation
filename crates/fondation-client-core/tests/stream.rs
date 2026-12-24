mod support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use fondation_client_core::{
    ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger, SecureStore,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::json;
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

struct NoStore;
impl SecureStore for NoStore {
    fn get(&self, _: String) -> Option<String> {
        None
    }
    fn set(&self, _: String, _: String) {}
    fn remove(&self, _: String) {}
}
#[derive(Default)]
struct Events(Mutex<Vec<ClientEvent>>);
impl ClientObserver for Events {
    fn on_event(&self, e: ClientEvent) {
        self.0.lock().unwrap().push(e);
    }
}
impl Events {
    fn all(&self) -> Vec<ClientEvent> {
        self.0.lock().unwrap().clone()
    }
    fn count(&self, want: &ClientEvent) -> usize {
        self.all().iter().filter(|e| *e == want).count()
    }
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

fn state(s: ConnectionState) -> ClientEvent {
    ClientEvent::ConnectionStateChanged { state: s }
}

fn client_with(dir: &std::path::Path, obs: Arc<dyn ClientObserver>) -> Arc<FondationClient> {
    FondationClient::new(
        dir.to_string_lossy().into_owned(),
        Arc::new(NoStore),
        obs,
        Arc::new(NoLog),
    )
    .unwrap()
}

async fn wait_for(what: &str, limit: Duration, mut ok: impl FnMut() -> bool) {
    let end = Instant::now() + limit;
    while !ok() {
        assert!(Instant::now() < end, "timeout waiting for {what}");
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

async fn create_project(base: &str, token: &str, root: &std::path::Path, n: usize) {
    let dir = root.join(format!("proj-{n}"));
    std::fs::create_dir_all(&dir).unwrap();
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/dispatch"))
        .bearer_auth(token)
        .json(&json!({
            "idempotency_key": format!("k_00000000-0000-4000-8000-{n:012}"),
            "command": {"type": "create_project", "project_id": format!("p{n}"),
                        "name": format!("demo-{n}"), "root_path": dir.to_string_lossy()}
        }))
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
}

#[tokio::test(flavor = "multi_thread")]
async fn event_reaches_observer() {
    let (addr, _rt, dir, token) = support::spawn().await;
    let base = format!("http://{addr}");
    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = client_with(data.path(), events.clone());
    c.attach(base.clone(), Some(token.clone())).await.unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    wait_for("first shell", Duration::from_secs(5), || {
        events.count(&ClientEvent::ShellChanged) >= 1
    })
    .await;
    let before = events.count(&ClientEvent::ShellChanged);

    create_project(&base, &token, dir.path(), 1).await;
    wait_for("shell changed", Duration::from_secs(5), || {
        events.count(&ClientEvent::ShellChanged) > before
    })
    .await;
    let shell = c.shell().unwrap();
    assert!(
        shell.projects.iter().any(|p| p.name == "demo-1"),
        "{shell:?}"
    );
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn reconnects_after_restart() {
    let mut d = support::TestDaemon::start().await;
    let base = d.url();
    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = client_with(data.path(), events.clone());
    c.attach(base.clone(), Some(d.api_token.clone()))
        .await
        .unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    wait_for("first shell", Duration::from_secs(5), || {
        events.count(&ClientEvent::ShellChanged) >= 1
    })
    .await;
    // Everything of the first connection has been delivered: only what follows is the reconnect.
    let mark = events.all().len();

    d.restart().await;
    wait_for("back online", Duration::from_secs(15), || {
        let ev = events.all();
        let tail = &ev[mark..];
        let pos = |e: &ClientEvent| tail.iter().position(|x| x == e);
        let (Some(c), Some(o)) = (
            pos(&state(ConnectionState::Connecting)),
            pos(&state(ConnectionState::Online)),
        ) else {
            return false;
        };
        c < o && tail[o..].contains(&ClientEvent::ShellChanged)
    })
    .await;
    assert_eq!(c.connection_state(), ConnectionState::Online);
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn bad_protocol_stops() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let accepted = Arc::new(AtomicUsize::new(0));
    let counter = accepted.clone();
    tokio::spawn(async move {
        loop {
            let Ok((sock, _)) = listener.accept().await else {
                return;
            };
            let counter = counter.clone();
            tokio::spawn(async move {
                let Ok(mut ws) = tokio_tungstenite::accept_async(sock).await else {
                    return;
                };
                counter.fetch_add(1, Ordering::SeqCst);
                let frame =
                    r#"{"protocol_version":3,"request_id":null,"payload":{"frame":"shell"}}"#;
                let _ = ws.send(Message::text(frame)).await;
                while ws.next().await.is_some() {}
            });
        }
    });

    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = client_with(data.path(), events.clone());
    // The fake server has no HTTP API: the shell load fails, the transport stays set.
    let _ = c.attach(format!("http://{addr}"), Some("t".into())).await;
    c.start();
    wait_for("incompatible", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Incompatible
    })
    .await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(
        accepted.load(Ordering::SeqCst),
        1,
        "no reconnect after a bad frame"
    );
    assert_eq!(c.connection_state(), ConnectionState::Incompatible);
    wait_for("event", Duration::from_secs(2), || {
        events.count(&state(ConnectionState::Incompatible)) == 1
    })
    .await;
    // Every call that needs the daemon says why while the state is `Incompatible`.
    let err = c.refresh_shell().await.unwrap_err();
    assert!(
        matches!(
            err,
            fondation_client_core::ClientError::ProtocolMismatch { got: 3 }
        ),
        "{err:?}"
    );
}

struct SlowObserver {
    first: AtomicUsize,
    seen: AtomicUsize,
}
impl ClientObserver for SlowObserver {
    fn on_event(&self, _: ClientEvent) {
        self.seen.fetch_add(1, Ordering::SeqCst);
        std::thread::sleep(Duration::from_millis(200));
        if self.first.fetch_add(1, Ordering::SeqCst) == 0 {
            panic!("observer panics on purpose");
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn slow_observer_does_not_block() {
    let (addr, _rt, dir, token) = support::spawn().await;
    let base = format!("http://{addr}");
    let data = tempfile::tempdir().unwrap();
    let obs = Arc::new(SlowObserver {
        first: AtomicUsize::new(0),
        seen: AtomicUsize::new(0),
    });
    let c = client_with(data.path(), obs.clone());
    c.attach(base.clone(), Some(token.clone())).await.unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    for n in 0..50 {
        create_project(&base, &token, dir.path(), n).await;
    }
    wait_for("50 projects", Duration::from_secs(5), || {
        c.shell().is_some_and(|s| s.projects.len() == 50)
    })
    .await;
    assert_eq!(c.connection_state(), ConnectionState::Online);
    // The observer survived its own panic and still gets events.
    wait_for("observer alive", Duration::from_secs(5), || {
        obs.seen.load(Ordering::SeqCst) >= 2
    })
    .await;
    c.stop();
}

#[derive(Default)]
struct MemStore(Mutex<std::collections::HashMap<String, String>>);
impl SecureStore for MemStore {
    fn get(&self, key: String) -> Option<String> {
        self.0.lock().unwrap().get(&key).cloned()
    }
    fn set(&self, key: String, value: String) {
        self.0.lock().unwrap().insert(key, value);
    }
    fn remove(&self, key: String) {
        self.0.lock().unwrap().remove(&key);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn revoked_over_websocket_emits_once_and_stops() {
    let (addr, rt, _dir, token) = support::spawn().await;
    let mut s = rt.store.get_settings().unwrap();
    s.device_approval = fondation_protocol::DeviceApproval::Never;
    rt.store.save_settings(&s, 0).unwrap();
    let base = format!("http://{addr}");
    let http = reqwest::Client::new();
    let link: serde_json::Value = http
        .get(format!(
            "{base}/api/pair/scoped?scopes=all&label=phone&host=127.0.0.1"
        ))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = FondationClient::new(
        data.path().to_string_lossy().into_owned(),
        Arc::new(MemStore::default()),
        events.clone(),
        Arc::new(NoLog),
    )
    .unwrap();
    let fondation_client_core::PairOutcome::Paired { client_id } = c
        .pair(link["uri"].as_str().unwrap().to_string())
        .await
        .unwrap()
    else {
        panic!("not paired")
    };
    c.attach(base.clone(), None).await.unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;

    let resp = http
        .delete(format!("{base}/api/pair/clients/{client_id}"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success());
    wait_for("revoked", Duration::from_secs(10), || {
        c.connection_state() == ConnectionState::Revoked
    })
    .await;
    // No reconnect loop afterwards: the state stays and the event came once.
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(c.connection_state(), ConnectionState::Revoked);
    assert_eq!(events.count(&state(ConnectionState::Revoked)), 1);
    let after_revoke = events
        .all()
        .iter()
        .skip_while(|e| **e != state(ConnectionState::Revoked))
        .count();
    assert_eq!(after_revoke, 1, "nothing follows Revoked");
}

#[tokio::test(flavor = "multi_thread")]
async fn stop_leaves_offline_and_silent() {
    let (addr, _rt, _dir, token) = support::spawn().await;
    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = client_with(data.path(), events.clone());
    c.attach(format!("http://{addr}"), Some(token))
        .await
        .unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    c.stop();
    assert_eq!(c.connection_state(), ConnectionState::Offline);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(c.connection_state(), ConnectionState::Offline);
    let ev = events.all();
    let last_offline = ev
        .iter()
        .rposition(|e| *e == state(ConnectionState::Offline))
        .expect("Offline announced");
    assert!(
        ev[last_offline..]
            .iter()
            .all(|e| !matches!(e, ClientEvent::ConnectionStateChanged { .. })
                || *e == state(ConnectionState::Offline)),
        "state event after stop: {:?}",
        &ev[last_offline..]
    );
    assert_eq!(
        ev.iter()
            .rfind(|e| matches!(e, ClientEvent::ConnectionStateChanged { .. })),
        Some(&state(ConnectionState::Offline))
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn attach_stops_the_running_stream() {
    let (addr, _rt, _dir, token) = support::spawn().await;
    let base = format!("http://{addr}");
    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = client_with(data.path(), events.clone());
    c.attach(base.clone(), Some(token.clone())).await.unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    c.attach(base, Some(token)).await.unwrap();
    assert_eq!(c.connection_state(), ConnectionState::Offline);
    tokio::time::sleep(Duration::from_secs(1)).await;
    // The old loop is gone: it did not bring the state back up.
    assert_eq!(c.connection_state(), ConnectionState::Offline);
    c.start();
    wait_for("online again", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    c.stop();
}

/// A daemon that drops the socket right after the shell frame is tried twice a second at most.
#[tokio::test(flavor = "multi_thread")]
async fn quick_close_after_shell_keeps_backing_off() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let accepted = Arc::new(AtomicUsize::new(0));
    let counter = accepted.clone();
    tokio::spawn(async move {
        loop {
            let Ok((sock, _)) = listener.accept().await else {
                return;
            };
            let counter = counter.clone();
            tokio::spawn(async move {
                let Ok(mut ws) = tokio_tungstenite::accept_async(sock).await else {
                    return;
                };
                counter.fetch_add(1, Ordering::SeqCst);
                let frame =
                    r#"{"protocol_version":2,"request_id":null,"payload":{"frame":"shell"}}"#;
                let _ = ws.send(Message::text(frame)).await;
                let _ = ws.close(None).await;
            });
        }
    });
    let data = tempfile::tempdir().unwrap();
    let c = client_with(data.path(), Arc::new(Events::default()));
    let _ = c.attach(format!("http://{addr}"), Some("t".into())).await;
    c.start();
    tokio::time::sleep(Duration::from_millis(3500)).await;
    c.stop();
    let n = accepted.load(Ordering::SeqCst);
    // Waits of 0.02 s, then 0.5 s (the restart window): connections at about 0, 0.02, 0.52, 1.02
    // and so on. A reset after each shell frame would give more than 50.
    assert!((3..=9).contains(&n), "{n} connections in 3.5 s");
}
