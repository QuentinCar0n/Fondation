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
    let app = fondation_remote::build_router(rt)
        .route("/test/big", axum::routing::get(big))
        .route("/test/headers", axum::routing::get(headers_of))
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

/// The request headers as the daemon sees them.
async fn headers_of(h: axum::http::HeaderMap) -> String {
    h.keys()
        .map(|k| k.as_str().to_string())
        .collect::<Vec<_>>()
        .join(",")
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
async fn sign_in_machines_attach_and_stream_through_the_tunnel() {
    let r = rig().await;
    // A wrong code is a server error with the service's message, and stores nothing.
    let err = r
        .client
        .account_sign_in_with_code(
            r.fake.url.clone(),
            "a@fondation-test.invalid".into(),
            "0000".into(),
            None,
        )
        .await
        .unwrap_err();
    assert!(
        matches!(err, ClientError::Server { code: 400, ref detail } if detail == "Wrong code."),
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
        .register_push_token(PushPlatform::Fcm, "tok-1".into(), false)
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
    // `notify_waiters` is lost when the link task is not waiting yet: kill again until it works.
    until("second link", 10, || {
        r.fake.kill_links();
        r.fake.links() >= 2
    })
    .await;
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
    assert!(matches!(err, ClientError::Trust { .. }), "{err:?}");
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

// ---- review round: pin, https, tunnel death, store, bridge ----

struct DroppingStore;
impl SecureStore for DroppingStore {
    fn get(&self, _: String) -> Option<String> {
        None
    }
    fn set(&self, _: String, _: String) {}
    fn remove(&self, _: String) {}
}

#[tokio::test(flavor = "multi_thread")]
async fn a_store_that_drops_writes_stops_the_sign_in_before_any_request() {
    let r = rig().await;
    let data = tempfile::tempdir().unwrap();
    let client = FondationClient::new(
        data.path().to_string_lossy().into_owned(),
        Arc::new(DroppingStore),
        Arc::new(Events::default()),
        Arc::new(NoLog),
    )
    .unwrap();
    let err = client
        .account_sign_in_with_code(
            r.fake.url.clone(),
            "a@fondation-test.invalid".into(),
            "1234 5678".into(),
            None,
        )
        .await
        .unwrap_err();
    assert!(
        matches!(err, ClientError::InvalidState { ref detail } if detail.contains("secure store")),
        "{err:?}"
    );
    assert_eq!(r.fake.verify_calls(), 0, "no sign-in request went out");
}

#[tokio::test(flavor = "multi_thread")]
async fn plain_http_is_refused_except_on_this_machine() {
    let r = rig().await;
    for url in [
        "http://example.com",
        "ftp://example.com",
        "http://127.0.0.1.evil.example",
    ] {
        let e = r
            .client
            .account_request_code(url.into(), "a@fondation-test.invalid".into())
            .await
            .unwrap_err();
        assert!(
            matches!(e, ClientError::Network { ref detail } if detail.contains("https")),
            "{url}: {e:?}"
        );
        let e = r
            .client
            .account_sign_in_with_code(
                url.into(),
                "a@fondation-test.invalid".into(),
                "1".into(),
                None,
            )
            .await
            .unwrap_err();
        assert!(matches!(e, ClientError::Network { .. }), "{url}: {e:?}");
    }
    assert_eq!(r.fake.verify_calls(), 0);
    assert!(
        r.store.get("device_key".into()).is_none(),
        "nothing was created for a refused URL"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn the_root_is_pinned_and_a_changed_root_is_refused() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    let pin = r.store.get("device_cert".into()).unwrap();
    assert!(pin.contains("root_device_id") && pin.contains("root_sign_pub"));
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();

    // The service starts naming another root, with a perfectly valid chain under it.
    r.fake.switch_root();
    let err = r
        .client
        .attach_via_connect(r.fake.host_id())
        .await
        .unwrap_err();
    assert!(matches!(err, ClientError::RootChanged), "{err:?}");
    // Signing in again to the same account does not re-pin: the sign-in itself is refused.
    let err = r
        .client
        .account_sign_in_with_code(
            r.fake.url.clone(),
            "tester@fondation-test.invalid".into(),
            "1234 5678".into(),
            None,
        )
        .await
        .unwrap_err();
    assert!(matches!(err, ClientError::RootChanged), "{err:?}");
    // The pin itself is unchanged (the certificate part was cleared and is synced again later).
    let kept: serde_json::Value =
        serde_json::from_str(&r.store.get("device_cert".into()).unwrap()).unwrap();
    let was: serde_json::Value = serde_json::from_str(&pin).unwrap();
    for field in ["account_id", "root_device_id", "root_sign_pub"] {
        assert_eq!(kept[field], was[field], "{field}");
    }

    // Another account starts clean: its own root is pinned, the old pin is gone.
    r.fake.new_account();
    sign_in(&r).await;
    assert_ne!(r.store.get("device_cert".into()).unwrap_or_default(), pin);
    r.client.account_machines().await.unwrap();
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    assert_ne!(r.store.get("device_cert".into()).unwrap(), pin);
}

#[tokio::test(flavor = "multi_thread")]
async fn sign_in_name_and_push_arguments() {
    let r = rig().await;
    r.client
        .account_sign_in_with_code(
            r.fake.url.clone(),
            "a@fondation-test.invalid".into(),
            "1234 5678".into(),
            Some("  Pixel de Test  ".into()),
        )
        .await
        .unwrap();
    assert_eq!(r.fake.device_names(), vec!["Pixel de Test".to_string()]);
    r.client.account_machines().await.unwrap();
    let e = r
        .client
        .register_push_token(PushPlatform::Apns, "  ".into(), false)
        .await
        .unwrap_err();
    assert!(matches!(e, ClientError::Server { code: 400, .. }), "{e:?}");
    assert!(r.fake.pushes().is_empty());
    r.client
        .register_push_token(PushPlatform::Apns, "ab".repeat(32), true)
        .await
        .unwrap();
    assert_eq!(r.fake.pushes()[0]["sandbox"], true);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_tunnel_the_relay_keeps_refusing_ends_as_sign_in_required() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    r.client.start();
    until("online", 10, || {
        r.client.connection_state() == ConnectionState::Online
    })
    .await;
    r.fake.refuse_logins(true);
    // `notify_waiters` is lost when the link task is not waiting yet, here and in the two tests
    // below: each kills again until it works, as `a_dropped_link_is_replaced...` does.
    // Five refused logins with the reconnect backoff (0.3, 1, 2, 4, 8 s).
    until("sign-in required", 40, || {
        r.fake.kill_links();
        r.client.connection_state() == ConnectionState::SignInRequired
    })
    .await;
    assert!(r.fake.login_attempts() >= 5);
    let events = r.events.0.lock().unwrap();
    assert!(
        events.iter().any(|e| matches!(
            e,
            ClientEvent::ConnectionStateChanged {
                state: ConnectionState::SignInRequired
            }
        )),
        "{events:?}"
    );
}

async fn bridge_get(port: u16, secret: Option<&str>, path: &str) -> std::io::Result<Vec<u8>> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut tcp = tokio::net::TcpStream::connect(("127.0.0.1", port)).await?;
    let mut req = format!("GET {path} HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n");
    if let Some(s) = secret {
        req.push_str(&format!("x-fondation-bridge: {s}\r\n"));
    }
    req.push_str("\r\n");
    tcp.write_all(req.as_bytes()).await?;
    let mut out = Vec::new();
    let _ = tokio::time::timeout(Duration::from_secs(8), tcp.read_to_end(&mut out)).await;
    Ok(out)
}

#[tokio::test(flavor = "multi_thread")]
async fn the_bridge_checks_the_secret_and_keeps_it_from_the_daemon() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    let (port, secret) = r.client.bridge_endpoint().unwrap();
    // No secret, wrong secret: closed without an answer.
    assert!(
        bridge_get(port, None, "/test/headers")
            .await
            .unwrap()
            .is_empty()
    );
    assert!(
        bridge_get(port, Some("nope"), "/test/headers")
            .await
            .unwrap()
            .is_empty()
    );
    // The right secret: served, and the header never reaches the daemon.
    let ok = String::from_utf8_lossy(
        &bridge_get(port, Some(&secret), "/test/headers")
            .await
            .unwrap(),
    )
    .to_lowercase();
    assert!(ok.starts_with("http/1.1 200"), "{ok}");
    assert!(!ok.contains("x-fondation-bridge"), "{ok}");
    assert!(ok.contains("host"), "{ok}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_connection_that_never_sends_a_head_is_closed_quickly() {
    use tokio::io::AsyncReadExt;
    let r = rig().await;
    sign_in(&r).await;
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    let (port, _) = r.client.bridge_endpoint().unwrap();
    let mut idle = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .unwrap();
    let started = std::time::Instant::now();
    let mut b = [0u8; 1];
    let n = tokio::time::timeout(Duration::from_secs(6), idle.read(&mut b))
        .await
        .expect("closed in time")
        .unwrap_or(0);
    assert_eq!(n, 0);
    assert!(
        started.elapsed() < Duration::from_secs(4),
        "{:?}",
        started.elapsed()
    );
    // Many idle connections do not stop a good one.
    let mut held = Vec::new();
    for _ in 0..64 {
        if let Ok(c) = tokio::net::TcpStream::connect(("127.0.0.1", port)).await {
            held.push(c);
        }
    }
    r.client.refresh_shell().await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stalled_local_reader_loses_its_stream_and_the_session_carries_on() {
    use tokio::io::AsyncWriteExt;
    let r = rig().await;
    sign_in(&r).await;
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    let (port, secret) = r.client.bridge_endpoint().unwrap();
    let mut slow = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .unwrap();
    slow.write_all(
        format!("GET /test/big HTTP/1.1\r\nhost: x\r\nx-fondation-bridge: {secret}\r\n\r\n")
            .as_bytes(),
    )
    .await
    .unwrap();
    // Nobody reads `slow`: the client ends that stream with a CLOSE once 10 MiB are waiting.
    until("close for the stalled stream", 20, || {
        r.fake.closes_seen() >= 1
    })
    .await;
    // The session and the other streams are fine (the daemon side may still be flushing the
    // rest of the 64 MiB the client now drops, so give the request time).
    let mut ok = false;
    for _ in 0..30 {
        if r.client.refresh_shell().await.is_ok() {
            ok = true;
            break;
        }
    }
    assert!(ok, "requests work while the stalled stream is gone");
    assert_eq!(r.fake.live_links(), 1);
    assert_eq!(r.fake.links(), 1, "no reconnect was needed");
}

// ---- second review round ----

#[tokio::test(flavor = "multi_thread")]
async fn a_sign_in_as_another_account_cannot_reset_the_pin_under_a_running_attach() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    // The attach (account A) is slow at the device list; meanwhile a sign-in as B starts.
    r.fake.delay_devices(500);
    let client = Arc::clone(&r.client);
    let host = r.fake.host_id();
    let attach = tokio::spawn(async move { client.attach_via_connect(host).await });
    tokio::time::sleep(Duration::from_millis(150)).await;
    r.fake.arm_new_account();
    let client = Arc::clone(&r.client);
    let url = r.fake.url.clone();
    let sign_b = tokio::spawn(async move {
        client
            .account_sign_in_with_code(
                url,
                "b@fondation-test.invalid".into(),
                "1234 5678".into(),
                None,
            )
            .await
    });
    // The attach checks the pin as A (it holds the account lock from session read to pin check).
    // Its tunnel then has no token: the one of B is not for a tunnel of A ...
    let attached = attach.await.unwrap();
    assert!(
        matches!(attached, Ok(()) | Err(ClientError::Unauthorized)),
        "{attached:?}"
    );
    sign_b.await.unwrap().unwrap();
    // ... and B's pin is the one that stands: its account and its root.
    let pin: serde_json::Value =
        serde_json::from_str(&r.store.get("device_cert".into()).unwrap()).unwrap();
    let session: serde_json::Value =
        serde_json::from_str(&r.store.get("account_session".into()).unwrap()).unwrap();
    assert_eq!(pin["account_id"], "acc_2");
    assert_eq!(session["account_id"], "acc_2");
    r.fake.delay_devices(0);
    r.client.account_machines().await.unwrap();
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn sign_out_forgets_the_account_but_keeps_the_device_identity() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    until("link up", 5, || r.fake.live_links() == 1).await;
    let key = r.store.get("device_key".into()).unwrap();
    r.client.account_sign_out().await.unwrap();
    assert_eq!(r.fake.logouts(), 1);
    assert!(r.store.get("account_session".into()).is_none());
    assert!(
        r.store.get("device_cert".into()).is_none(),
        "the pin goes with it"
    );
    assert_eq!(
        r.store.get("device_key".into()).unwrap(),
        key,
        "same device identity"
    );
    until("tunnel closed", 5, || r.fake.live_links() == 0).await;
    let e = r.client.account_machines().await.unwrap_err();
    assert!(matches!(e, ClientError::Unauthorized), "{e:?}");
    // Signing in again starts clean and re-pins.
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    assert!(
        r.store
            .get("device_cert".into())
            .unwrap()
            .contains("root_device_id")
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_root_change_found_by_the_tunnels_token_refresh_is_terminal() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    r.client.start();
    until("online", 10, || {
        r.client.connection_state() == ConnectionState::Online
    })
    .await;
    // The access token is stale, the service now names another root, the link drops.
    let mut session: serde_json::Value =
        serde_json::from_str(&r.store.get("account_session".into()).unwrap()).unwrap();
    session["obtained_at_ms"] = serde_json::json!(0);
    r.store.set("account_session".into(), session.to_string());
    r.fake.switch_root();
    until("account root changed", 15, || {
        r.fake.kill_links();
        r.client.connection_state() == ConnectionState::AccountRootChanged
    })
    .await;
    // No retry loop: the relay is not dialed again.
    let attempts = r.fake.login_attempts();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(r.fake.login_attempts(), attempts);
    assert_eq!(
        r.client.connection_state(),
        ConnectionState::AccountRootChanged
    );
    // The error to act on, as the app sees it.
    let e = r
        .client
        .attach_via_connect(r.fake.host_id())
        .await
        .unwrap_err();
    assert!(matches!(e, ClientError::RootChanged), "{e:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_new_sign_in_to_the_same_account_clears_the_old_certificate_but_keeps_the_pin() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    let before: serde_json::Value =
        serde_json::from_str(&r.store.get("device_cert".into()).unwrap()).unwrap();
    assert!(before["cert_sig"].is_string());
    // The service cannot list devices during the second sign-in: the old certificate must not
    // be kept as if it were current.
    r.fake.fail_devices(true);
    sign_in(&r).await;
    let after: serde_json::Value =
        serde_json::from_str(&r.store.get("device_cert".into()).unwrap()).unwrap();
    assert!(
        after.get("cert_sig").is_none() && after.get("issuer").is_none(),
        "{after}"
    );
    assert_eq!(after["root_device_id"], before["root_device_id"]);
    assert_eq!(after["root_sign_pub"], before["root_sign_pub"]);
    // The next sync brings the current one.
    r.fake.fail_devices(false);
    let mut session: serde_json::Value =
        serde_json::from_str(&r.store.get("account_session".into()).unwrap()).unwrap();
    session["obtained_at_ms"] = serde_json::json!(0);
    r.store.set("account_session".into(), session.to_string());
    r.client.account_machines().await.unwrap();
    let again: serde_json::Value =
        serde_json::from_str(&r.store.get("device_cert".into()).unwrap()).unwrap();
    assert_eq!(again["cert_sig"], before["cert_sig"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_unreadable_device_key_is_replaced_only_before_an_account_session_exists() {
    let r = rig().await;
    // Nothing signed in: a value of the old 96-byte format is replaced by a new identity.
    r.store.set("device_key".into(), base64_url(&[7u8; 96]));
    sign_in(&r).await;
    let key = r.store.get("device_key".into()).unwrap();
    assert_ne!(key, base64_url(&[7u8; 96]));
    assert_eq!(key.len(), 86, "64 bytes, base64url without padding");
    // Signed in: a damaged value is an error that says what to do, and is left as it is.
    r.store.set("device_key".into(), "damaged".into());
    let e = r
        .client
        .account_sign_in_with_code(
            r.fake.url.clone(),
            "a@fondation-test.invalid".into(),
            "1234 5678".into(),
            None,
        )
        .await
        .unwrap_err();
    assert!(
        matches!(e, ClientError::InvalidState { ref detail } if detail.contains("sign out")),
        "{e:?}"
    );
    assert_eq!(r.store.get("device_key".into()).unwrap(), "damaged");
    // After signing out the install is fresh again and the identity is recreated.
    r.client.account_sign_out().await.unwrap();
    sign_in(&r).await;
    assert_ne!(r.store.get("device_key".into()).unwrap(), "damaged");
}

fn base64_url(b: &[u8]) -> String {
    support::fake_connect::b64(b)
}

#[tokio::test(flavor = "multi_thread")]
async fn a_changed_root_seen_by_a_refresh_sticks_until_sign_out() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    // The service now names another root; the next refresh notices.
    r.fake.switch_root();
    let mut session: serde_json::Value =
        serde_json::from_str(&r.store.get("account_session".into()).unwrap()).unwrap();
    session["obtained_at_ms"] = serde_json::json!(0);
    r.store.set("account_session".into(), session.to_string());
    let e = r.client.account_machines().await.unwrap_err();
    assert!(matches!(e, ClientError::RootChanged), "{e:?}");
    let cert: serde_json::Value =
        serde_json::from_str(&r.store.get("device_cert".into()).unwrap()).unwrap();
    assert_eq!(cert["root_changed"], true);
    // The refresh stored a fresh session, yet every call keeps failing the same way.
    let e = r.client.account_machines().await.unwrap_err();
    assert!(matches!(e, ClientError::RootChanged), "{e:?}");
    // Signing out clears it, the pin included.
    r.client.account_sign_out().await.unwrap();
    assert!(r.store.get("device_cert".into()).is_none());
}

fn new_client_on(dir: &std::path::Path, store: Arc<MemStore>) -> Arc<FondationClient> {
    FondationClient::new(
        dir.to_string_lossy().into_owned(),
        store,
        Arc::new(Events::default()),
        Arc::new(NoLog),
    )
    .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn sign_out_deletes_the_cached_shells_of_the_accounts_machines() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    assert!(r.client.shell().is_some());
    let dir = r._dirs[1].path().to_path_buf();
    let store = r.store.clone();
    // Dropping the only client flushes its cache writes to the file.
    drop(r.client);
    // Without a sign-out, the next start shows the machine's cached shell.
    let client = new_client_on(&dir, store.clone());
    assert!(client.shell().is_some(), "cached shell of the machine");
    // Signing out empties what is shown and deletes the rows.
    client.account_sign_out().await.unwrap();
    assert!(client.shell().is_none());
    assert!(client.timeline("thr_1".into()).is_empty());
    drop(client);
    let after = new_client_on(&dir, store);
    assert!(after.shell().is_none(), "the account's cache is gone");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_sign_out_during_attach_drops_the_tunnel_it_would_install() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    // The device list answers late: the attach is inside `prepare_attach` meanwhile.
    r.fake.delay_devices(1500);
    let client = r.client.clone();
    let host = r.fake.host_id();
    let attach = tokio::spawn(async move { client.attach_via_connect(host).await });
    tokio::time::sleep(Duration::from_millis(400)).await;
    r.client.account_sign_out().await.unwrap();
    // The sign-out removes the session before the tunnel can log in (`Unauthorized`), or the
    // tunnel is up and the install is refused (`InvalidState`): either way the attach fails.
    let err = attach.await.unwrap().unwrap_err();
    assert!(
        matches!(
            err,
            ClientError::Unauthorized | ClientError::InvalidState { .. }
        ),
        "{err:?}"
    );
    // Nothing was installed: no transport, no tunnel left running.
    let e = r.client.refresh_shell().await.unwrap_err();
    assert!(matches!(e, ClientError::InvalidState { .. }), "{e:?}");
    assert!(r.client.shell().is_none());
    until("no tunnel", 5, || r.fake.live_links() == 0).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_machine_that_wants_approval_on_redial_stops_the_tunnel_with_one_notice() {
    let r = rig().await;
    sign_in(&r).await;
    r.client.account_machines().await.unwrap();
    r.client.attach_via_connect(r.fake.host_id()).await.unwrap();
    r.client.start();
    until("online", 10, || {
        r.client.connection_state() == ConnectionState::Online
    })
    .await;
    r.fake.require_approval(true);
    let notices = || {
        r.events
            .0
            .lock()
            .unwrap()
            .iter()
            .filter(|e| matches!(e, ClientEvent::NoticePosted { message } if message.contains("approved")))
            .count()
    };
    until("notice", 10, || {
        r.fake.kill_links();
        notices() == 1
    })
    .await;
    until("stream stopped", 5, || {
        r.client.connection_state() == ConnectionState::Offline
    })
    .await;
    // No redial loop: the machine is not dialed again, and the notice is not repeated.
    let attempts = r.fake.login_attempts();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(r.fake.login_attempts(), attempts);
    assert_eq!(notices(), 1);
}
