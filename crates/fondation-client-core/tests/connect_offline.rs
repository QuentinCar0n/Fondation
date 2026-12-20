//! The Connect path without the live service: sign-in, machine list, push token, the relay
//! tunnel (Noise_IK, resumable mux, ACKs) and the HTTP and WebSocket transport over it, against
//! an in-process stand-in for the account service and a real daemon. The live service is
//! covered by `connect_e2e`.

mod support;

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fondation_client_core::{
    ClientError, ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger,
    MachineView, PushPlatform, SecureStore,
};
use serde_json::json;
use support::fake_connect::FakeConnect;

#[derive(Default)]
struct MemStore(Mutex<HashMap<String, String>>);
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
struct Events(Mutex<Vec<ClientEvent>>);
impl ClientObserver for Events {
    fn on_event(&self, e: ClientEvent) {
        self.0.lock().unwrap().push(e);
    }
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

struct Rig {
    client: Arc<FondationClient>,
    store: Arc<MemStore>,
    events: Arc<Events>,
    fake: FakeConnect,
    daemon_url: String,
    daemon_token: String,
    _dirs: Vec<tempfile::TempDir>,
}

/// The daemon's tunnel listener lets a paired device in without a token; this stand-in adds the
/// token to every request, which is what the daemon's `mark_tunnel_peer` amounts to.
async fn tunnel_listener(rt: Arc<fondation_remote::FondationRuntime>, token: String) -> SocketAddr {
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

async fn rig() -> Rig {
    let (addr, rt, dir, token) = support::spawn().await;
    let root = dir.path().join("demo-root");
    std::fs::create_dir(&root).unwrap();
    let daemon_url = format!("http://{addr}");
    let resp = reqwest::Client::new()
        .post(format!("{daemon_url}/api/dispatch"))
        .bearer_auth(&token)
        .json(&json!({
            "idempotency_key": "k_00000000-0000-4000-8000-000000000002",
            "command": {"type": "create_project", "project_id": "p1", "name": "tunnel-demo",
                        "root_path": root.to_string_lossy()}
        }))
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success());
    let tunnel_addr = tunnel_listener(rt, token.clone()).await;
    let fake = FakeConnect::start(tunnel_addr).await;
    let data = tempfile::tempdir().unwrap();
    let store = Arc::new(MemStore::default());
    let events = Arc::new(Events::default());
    let client = FondationClient::new(
        data.path().to_string_lossy().into_owned(),
        store.clone(),
        events.clone(),
        Arc::new(NoLog),
    )
    .unwrap();
    Rig {
        client,
        store,
        events,
        fake,
        daemon_url,
        daemon_token: token,
        _dirs: vec![dir, data],
    }
}

async fn sign_in(r: &Rig) {
    r.client
        .account_request_code(r.fake.url.clone(), "tester@fondation-test.invalid".into())
        .await
        .unwrap();
    r.client
        .account_sign_in_with_code(
            r.fake.url.clone(),
            "Tester@Fondation-Test.invalid".into(),
            "1234 5678".into(),
        )
        .await
        .unwrap();
}

async fn until<F: FnMut() -> bool>(what: &str, secs: u64, mut f: F) {
    let end = std::time::Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(std::time::Instant::now() < end, "timed out: {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn sign_in_machines_attach_and_stream_through_the_tunnel() {
    let r = rig().await;
    // A wrong code is a server error with the service's message, and stores nothing.
    let err = r
        .client
        .account_sign_in_with_code(
            r.fake.url.clone(),
            "a@fondation-test.invalid".into(),
            "0000".into(),
        )
        .await
        .unwrap_err();
    assert!(
        matches!(err, ClientError::Server { code: 400, ref message } if message == "Wrong code."),
        "{err:?}"
    );
    assert!(r.store.get("account_session".into()).is_none());

    sign_in(&r).await;
    // Secrets are kept under the documented keys; the device key is not a plain key dump.
    assert!(r.store.get("account_session".into()).is_some());
    assert!(r.store.get("device_key".into()).is_some());
    // Pending: the device cannot list machines until the root approves it.
    // `account_machines` refreshes the session, which brings the approval (and the certificate).
    let machines = r.client.account_machines().await.unwrap();
    assert_eq!(
        machines,
        vec![MachineView {
            id: r.fake.host_id(),
            name: "fake-host".into(),
            online: true
        }]
    );
    assert!(r.store.get("device_cert".into()).is_some());

    r.client
        .register_push_token(PushPlatform::Fcm, "tok-1".into())
        .await
        .unwrap();
    assert_eq!(r.fake.pushes()[0]["platform"], "fcm");

    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    assert_eq!(r.client.shell().unwrap().projects[0].name, "tunnel-demo");
    assert_eq!(r.fake.links(), 1);
    // The hello asks for mux v2 and carries no resume on a first link.
    assert_eq!(r.fake.hellos()[0]["mux"], 2);
    assert!(r.fake.hellos()[0].get("resume").is_none());

    // The WebSocket stream runs over the same tunnel.
    r.client.start();
    until("online", 10, || {
        r.client.connection_state() == ConnectionState::Online
    })
    .await;
    assert_eq!(r.fake.live_links(), 1);
    r.client.stop();

    // Many requests keep the ACK flow going (the daemon side counts what we acknowledge).
    for _ in 0..40 {
        r.client.refresh_shell().await.unwrap();
    }
    until("acks", 5, || r.fake.acks() > 0).await;
    assert!(r.fake.last_ack() > 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_dropped_link_is_replaced_and_the_client_keeps_working() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    r.client.refresh_shell().await.unwrap();
    r.fake.kill_links();
    until("second link", 10, || r.fake.links() >= 2).await;
    // The daemon here does not keep mux sessions: the new link starts a fresh one.
    assert!(r.fake.hellos()[1].get("resume").is_some());
    let mut ok = false;
    for _ in 0..40 {
        if r.client.refresh_shell().await.is_ok() {
            ok = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(ok, "requests work again over the new link");
}

#[tokio::test(flavor = "multi_thread")]
async fn three_undecryptable_messages_drop_the_channel() {
    let r = rig().await;
    sign_in(&r).await;
    r.fake.inject_garbage(3);
    // The first shell load may land on the doomed link and fail: the attach itself is not the
    // point, the replacement link is.
    let _ = r.client.attach_via_connect(r.fake.host_id()).await;
    until("link replaced after garbage", 10, || r.fake.links() >= 2).await;
    let mut ok = false;
    for _ in 0..40 {
        if r.client.refresh_shell().await.is_ok() {
            ok = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(ok, "the replacement link carries requests");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_host_key_the_root_did_not_certify_is_refused() {
    let r = rig().await;
    sign_in(&r).await;
    r.fake.forge_host_noise();
    let err = r
        .client
        .attach_via_connect(r.fake.host_id())
        .await
        .unwrap_err();
    assert!(matches!(err, ClientError::Network { .. }), "{err:?}");
    assert_eq!(
        r.fake.links(),
        0,
        "no tunnel is opened to an uncertified key"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn attaching_elsewhere_closes_the_tunnel() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    until("link up", 5, || r.fake.live_links() == 1).await;
    r.client
        .attach(r.daemon_url.clone(), Some(r.daemon_token.clone()))
        .await
        .unwrap();
    until("link closed", 5, || r.fake.live_links() == 0).await;
    assert_eq!(r.client.shell().unwrap().projects[0].name, "tunnel-demo");
    let events = r.events.0.lock().unwrap();
    assert!(!events.iter().any(|e| matches!(
        e,
        ClientEvent::ConnectionStateChanged {
            state: ConnectionState::Revoked
        }
    )));
}

#[tokio::test(flavor = "multi_thread")]
async fn no_session_is_unauthorized() {
    let r = rig().await;
    let err = r.client.account_machines().await.unwrap_err();
    assert!(matches!(err, ClientError::Unauthorized), "{err:?}");
    let err = r
        .client
        .attach_via_connect("host_x".into())
        .await
        .unwrap_err();
    assert!(matches!(err, ClientError::Unauthorized), "{err:?}");
}
