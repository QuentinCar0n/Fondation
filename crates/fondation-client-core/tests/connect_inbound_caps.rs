//! The tunnel's inbound caps are process-wide: this test lowers them, so it has a test binary
//! of its own (no other test runs in this process to see the lowered caps).
#![allow(dead_code)]

mod support;

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fondation_client_core::{
    ClientEvent, ClientObserver, FondationClient, LogLevel, Logger, SecureStore,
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
    let app = fondation_remote::build_router(rt)
        .route("/test/big", axum::routing::get(big))
        .layer(axum::middleware::map_request(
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

/// 64 MiB, to fill a local socket that nobody reads.
async fn big() -> axum::body::Body {
    let chunk = axum::body::Bytes::from(vec![0u8; 16 * 1024]);
    axum::body::Body::from_stream(futures_util::stream::iter(
        (0..4096).map(move |_| Ok::<_, std::io::Error>(chunk.clone())),
    ))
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
            None,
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
async fn many_stalled_readers_hit_the_global_cap_and_the_session_survives() {
    use tokio::io::AsyncWriteExt;
    // Small caps keep the test short: 3 MiB per stream, 6 MiB in all, 4 streams of 1.5 MiB+.
    // The guard puts the production caps back, also when an assertion fails.
    struct RestoreLimits;
    impl Drop for RestoreLimits {
        fn drop(&mut self) {
            FondationClient::set_inbound_limits(u64::MAX, u64::MAX);
        }
    }
    let _restore = RestoreLimits;
    FondationClient::set_inbound_limits(3 << 20, 6 << 20);
    let r = rig().await;
    sign_in(&r).await;
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    let (port, secret) = r.client.bridge_endpoint().unwrap();
    let mut slow = Vec::new();
    for _ in 0..4 {
        // A tiny receive buffer: the kernel absorbs little, so the client's queue is what grows.
        let sock = tokio::net::TcpSocket::new_v4().unwrap();
        sock.set_recv_buffer_size(4096).unwrap();
        let mut c = sock.connect(([127, 0, 0, 1], port).into()).await.unwrap();
        c.write_all(
            format!("GET /test/big HTTP/1.1\r\nhost: x\r\nx-fondation-bridge: {secret}\r\n\r\n")
                .as_bytes(),
        )
        .await
        .unwrap();
        slow.push(c);
    }
    until("a stalled stream closed", 60, || r.fake.closes_seen() >= 1).await;
    // The other local readers go away as well (their reader tasks end the streams).
    drop(slow);
    let mut ok = false;
    for _ in 0..30 {
        if r.client.refresh_shell().await.is_ok() {
            ok = true;
            break;
        }
    }
    assert!(ok);
    assert_eq!(r.fake.links(), 1, "no reconnect was needed");
}
