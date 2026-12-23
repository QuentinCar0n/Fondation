//! Restart while the account service is out of reach: the daemon keeps trusting the devices
//! of its last verified account answer, on the relay and on the LAN path, instead of refusing
//! every device until the service answers again.

use super::tests::{TestDevice, test_runtime};
use super::*;

/// A `/v1/hosts/me` answer: `root` is the account root (self-signed), `phone` is certified by
/// the root, and this machine's certificate is issued by the root.
fn hosts_me(
    rt: &FondationRuntime,
    st: &CloudState,
    root: &TestDevice,
    phone: &TestDevice,
) -> Value {
    let root_id = root.id();
    let dev = |d: &TestDevice, issuer: &str| {
        let cert = certs::device_cert(&d.id(), &d.noise_pub(), &d.sign_pub(), issuer);
        json!({
            "id": d.id(), "name": "Test device", "platform": "ios", "status": "approved",
            "noise_pub": certs::b64(&d.noise_pub()), "sign_pub": certs::b64(&d.sign_pub()),
            "cert_sig": certs::b64(&root.sign_msg(&cert)), "issuer": issuer,
        })
    };
    let host = certs::host_cert(
        &host_id_of(rt),
        &st.noise_public,
        &host_sign_pub(rt),
        &root_id,
    );
    json!({
        "status": "approved",
        "account_id": "acct_test",
        "root_device_id": root_id,
        "issuer": root_id,
        "cert_sig": certs::b64(&root.sign_msg(&host)),
        "devices": [dev(root, &root_id), dev(phone, &root_id)],
    })
}

/// Linked config pinned to `root`, pointing at `account_url`.
fn link(st: &CloudState, root: &TestDevice, account_url: &str) {
    let mut cfg = st.config();
    cfg.enabled = true;
    cfg.status = "linked".into();
    cfg.host_token = Some("host-token-for-tests".into());
    cfg.account_url = account_url.into();
    cfg.root_device_id = Some(root.id());
    cfg.root_sign_pub = Some(certs::b64(&root.sign_pub()));
    st.save(cfg);
}

/// An account service that answers `/v1/hosts/me` with `body`.
async fn account_server(body: Value) -> String {
    let app = Router::new().route(
        "/v1/hosts/me",
        get(move || {
            let b = body.clone();
            async move { Json(b) }
        }),
    );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    format!("http://{addr}")
}

/// A local address where nothing listens (the account service is down).
async fn dead_url() -> String {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    drop(l);
    format!("http://{addr}")
}

fn usable(st: &CloudState, id: &str) -> bool {
    st.devices_snapshot()
        .get(id)
        .is_some_and(|d| d.verified && d.status == "approved")
}

/// Runs the device side of the Noise handshake on a fresh router; returns the daemon's status.
async fn handshake(
    rt: &Arc<FondationRuntime>,
    st: &Arc<CloudState>,
    dev: &TestDevice,
) -> Option<String> {
    let (tx, mut rx) = mpsc::unbounded_channel();
    let router = FrameRouter::new(Arc::clone(rt), Arc::clone(st), tx);
    let ch = [3u8; 16];
    router
        .on_text(&json!({"type": "open", "channel": hex16(&ch), "device": dev.id()}).to_string())
        .await;
    let prologue = format!("fondation-relay/1\n{}\n{}", host_id_of(rt), dev.id());
    let mut init = snow::Builder::new(NOISE_PARAMS.parse().unwrap())
        .local_private_key(&dev.noise_priv)
        .unwrap()
        .remote_public_key(&st.noise_public)
        .unwrap()
        .prologue(prologue.as_bytes())
        .unwrap()
        .build_initiator()
        .unwrap();
    let mut m1 = vec![0u8; 256];
    let n = init
        .write_message(b"{\"client\":\"test\"}", &mut m1)
        .unwrap();
    let mut wire = ch.to_vec();
    wire.extend_from_slice(&m1[..n]);
    router.on_binary(&wire).await;
    let reply = tokio::time::timeout(Duration::from_secs(2), rx.recv())
        .await
        .ok()
        .flatten()?;
    let Message::Binary(reply) = reply else {
        return None;
    };
    let mut payload = vec![0u8; 256];
    let n = init.read_message(&reply[16..], &mut payload).ok()?;
    let v: Value = serde_json::from_slice(&payload[..n]).ok()?;
    v["status"].as_str().map(str::to_string)
}

#[tokio::test]
async fn a_restart_with_the_account_service_down_still_lets_known_devices_in() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let root = TestDevice::new(21);
    let phone = TestDevice::new(22);

    // Before the restart: the account answers, the daemon keeps a copy.
    let st = CloudState::load(dir.path());
    let body = hosts_me(&rt, &st, &root, &phone);
    link(&st, &root, &account_server(body).await);
    refresh(&rt, &st).await.expect("refresh");
    assert!(usable(&st, &phone.id()));
    let saved = std::fs::read_to_string(dir.path().join(DEVICE_CACHE_FILE)).unwrap();
    assert!(
        !saved.contains("host-token-for-tests"),
        "the copy holds no credential"
    );
    assert!(
        !saved.contains("acct_test"),
        "only what the device check needs"
    );

    // Restart: a new state from the same data dir, the account service is down.
    let st = CloudState::load(dir.path());
    link(&st, &root, &dead_url().await);
    assert!(refresh(&rt, &st).await.is_err());
    assert!(
        !usable(&st, &phone.id()),
        "nothing known before the copy is restored"
    );
    assert_eq!(restore_cached_devices(&rt, &st), 2);
    assert!(usable(&st, &phone.id()));
    assert_eq!(
        handshake(&rt, &st, &phone).await.as_deref(),
        Some("ok"),
        "the phone gets in while the account service is down"
    );
    // A device the account never certified still gets no answer.
    assert_eq!(handshake(&rt, &st, &TestDevice::new(23)).await, None);
}

#[tokio::test]
async fn a_copy_that_does_not_verify_or_is_old_is_not_trusted() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let root = TestDevice::new(31);
    let phone = TestDevice::new(32);
    let st = CloudState::load(dir.path());
    link(&st, &root, &dead_url().await);
    let body = hosts_me(&rt, &st, &root, &phone);
    let path = dir.path().join(DEVICE_CACHE_FILE);

    // Tampered: another Noise key for the phone. Its certificate no longer verifies.
    st.save_device_cache(&body);
    let mut v: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    v["devices"][1]["noise_pub"] = json!(certs::b64(&TestDevice::new(33).noise_pub()));
    std::fs::write(&path, serde_json::to_vec(&v).unwrap()).unwrap();
    restore_cached_devices(&rt, &st);
    assert!(!usable(&st, &phone.id()));
    st.devices.lock().clear();

    // Signed by another root than the pinned one: rejected and removed.
    let other = TestDevice::new(34);
    st.save_device_cache(&hosts_me(&rt, &st, &other, &phone));
    assert_eq!(restore_cached_devices(&rt, &st), 0);
    assert!(!path.exists());

    // Too old.
    st.save_device_cache(&body);
    let mut v: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    v["saved_ms"] = json!(now_ms() - DEVICE_CACHE_MAX_AGE.as_millis() as i64 - 1);
    std::fs::write(&path, serde_json::to_vec(&v).unwrap()).unwrap();
    assert_eq!(restore_cached_devices(&rt, &st), 0);

    // Root not pinned yet (trust on first use happens online only).
    st.save_device_cache(&body);
    let mut cfg = st.config();
    cfg.root_sign_pub = None;
    st.save(cfg);
    assert_eq!(restore_cached_devices(&rt, &st), 0);
}

#[tokio::test]
async fn revocation_and_forget_remove_the_copy() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let root = TestDevice::new(41);
    let phone = TestDevice::new(42);
    let st = CloudState::load(dir.path());
    let path = dir.path().join(DEVICE_CACHE_FILE);

    link(
        &st,
        &root,
        &account_server(json!({"status": "revoked"})).await,
    );
    st.save_device_cache(&hosts_me(&rt, &st, &root, &phone));
    assert!(path.exists());
    assert!(refresh(&rt, &st).await.is_err());
    assert!(!path.exists(), "a revoked machine forgets its devices");

    link(&st, &root, &dead_url().await);
    st.save_device_cache(&hosts_me(&rt, &st, &root, &phone));
    st.forget_local();
    assert!(!path.exists());
}

/// The private key of the relay is readable by this account alone, also in a data folder that
/// others can read.
#[test]
fn the_noise_key_is_private() {
    let dir = tempfile::tempdir().unwrap();
    super::CloudState::load(dir.path());
    let key = dir.path().join("cloud_noise.key");
    assert!(fondation_platform::secret_file::is_private(&key).unwrap());
}
