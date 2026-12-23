//! One client attached to a real daemon, directly or through the Connect bridge (a stand-in
//! account service and relay in front of the same daemon). A test of a transport-neutral call
//! runs its body on both.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fondation_client_core::{
    ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger, SecureStore,
};
use fondation_remote::FondationRuntime;
use serde_json::{Value, json};
use tempfile::TempDir;

use super::fake_connect::FakeConnect;

#[derive(Default)]
pub struct MemStore(pub Mutex<HashMap<String, String>>);
impl SecureStore for MemStore {
    fn get(&self, k: String) -> Option<String> {
        self.0.lock().unwrap().get(&k).cloned()
    }
    fn set(&self, k: String, v: String) {
        self.0.lock().unwrap().insert(k, v);
    }
    fn remove(&self, k: String) {
        self.0.lock().unwrap().remove(&k);
    }
}

#[derive(Default)]
pub struct Events(pub Mutex<Vec<ClientEvent>>);
impl ClientObserver for Events {
    fn on_event(&self, e: ClientEvent) {
        self.0.lock().unwrap().push(e);
    }
}
impl Events {
    pub fn all(&self) -> Vec<ClientEvent> {
        self.0.lock().unwrap().clone()
    }
}

/// Keeps the log lines, for the tests that look for secrets in them.
#[derive(Default)]
pub struct Lines(pub Mutex<Vec<String>>);
impl Logger for Lines {
    fn log(&self, _: LogLevel, m: String) {
        self.0.lock().unwrap().push(m);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Via {
    Direct,
    Bridge,
}
pub const BOTH: [Via; 2] = [Via::Direct, Via::Bridge];

pub struct Rig {
    pub via: Via,
    pub client: Arc<FondationClient>,
    pub store: Arc<MemStore>,
    pub events: Arc<Events>,
    pub log: Arc<Lines>,
    pub rt: Arc<FondationRuntime>,
    pub daemon_url: String,
    pub daemon_token: String,
    pub fake: Option<FakeConnect>,
    /// The daemon's data folder and the client's.
    pub daemon_dir: TempDir,
    pub data: TempDir,
}

pub fn new_client(
    data: &std::path::Path,
) -> (Arc<FondationClient>, Arc<MemStore>, Arc<Events>, Arc<Lines>) {
    let (store, events, log) = (
        Arc::new(MemStore::default()),
        Arc::new(Events::default()),
        Arc::new(Lines::default()),
    );
    let client = FondationClient::new(
        data.to_string_lossy().into_owned(),
        store.clone(),
        events.clone(),
        log.clone(),
    )
    .unwrap();
    (client, store, events, log)
}

/// The daemon's tunnel listener lets a paired device in without a token; this stand-in adds the
/// token to every request.
async fn tunnel_listener(rt: Arc<FondationRuntime>, token: String) -> SocketAddr {
    let app = fondation_remote::build_router(rt).layer(axum::middleware::map_request(
        move |mut req: axum::extract::Request| {
            let t = token.clone();
            async move {
                req.headers_mut()
                    .insert("authorization", format!("Bearer {t}").parse().unwrap());
                req
            }
        },
    ));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = axum::serve(l, app.into_make_service_with_connect_info::<SocketAddr>()).await;
    });
    addr
}

pub async fn sign_in(client: &FondationClient, fake: &FakeConnect) {
    client
        .account_sign_in_with_code(
            fake.url.clone(),
            "tester@fondation-test.invalid".into(),
            "1234 5678".into(),
            None,
        )
        .await
        .unwrap();
}

/// A daemon with the project `p1`, and a client attached to it.
pub async fn rig(via: Via) -> Rig {
    let (addr, rt, daemon_dir, daemon_token) = super::spawn().await;
    let daemon_url = format!("http://{addr}");
    let root = daemon_dir.path().join("demo-root");
    std::fs::create_dir(&root).unwrap();
    let data = tempfile::tempdir().unwrap();
    let (client, store, events, log) = new_client(data.path());
    let mut r = Rig {
        via,
        client,
        store,
        events,
        log,
        rt,
        daemon_url,
        daemon_token,
        fake: None,
        daemon_dir,
        data,
    };
    r.dispatch(
        json!({"type": "create_project", "project_id": "p1", "name": "demo",
                      "root_path": root.to_string_lossy()}),
    )
    .await;
    match via {
        Via::Direct => r
            .client
            .attach(r.daemon_url.clone(), Some(r.daemon_token.clone()))
            .await
            .unwrap(),
        Via::Bridge => {
            let tunnel = tunnel_listener(Arc::clone(&r.rt), r.daemon_token.clone()).await;
            let fake = FakeConnect::start(tunnel).await;
            sign_in(&r.client, &fake).await;
            r.client.attach_via_connect(fake.host_id()).await.unwrap();
            r.fake = Some(fake);
        }
    }
    r
}

impl Rig {
    /// A command sent by another client of the daemon.
    pub async fn dispatch(&self, command: Value) {
        let resp = reqwest::Client::new()
            .post(format!("{}/api/dispatch", self.daemon_url))
            .bearer_auth(&self.daemon_token)
            .json(&json!({
                "idempotency_key": format!("k_{}", uuid::Uuid::new_v4()),
                "command": command,
            }))
            .send()
            .await
            .unwrap();
        let status = resp.status();
        assert!(
            status.is_success(),
            "{status}: {}",
            resp.text().await.unwrap_or_default()
        );
    }

    pub async fn create_thread(&self, id: &str) {
        self.dispatch(
            json!({"type": "create_thread", "thread_id": id, "project_id": "p1",
            "title": format!("Thread {id}"), "provider_instance_id": "replay", "model_id": null,
            "runtime_mode": "auto", "interaction_mode": "default", "use_worktree": false,
            "base_branch": null, "parent_thread_id": null}),
        )
        .await;
    }

    pub async fn online(&self) {
        self.client.start();
        until("online", || {
            self.client.connection_state() == ConnectionState::Online
        })
        .await;
    }
}

pub async fn until(what: &str, mut f: impl FnMut() -> bool) {
    let end = std::time::Instant::now() + Duration::from_secs(20);
    while !f() {
        assert!(std::time::Instant::now() < end, "timed out: {what}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}
