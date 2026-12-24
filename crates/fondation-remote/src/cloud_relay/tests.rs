//! In-process tests: a snow initiator plays the device, the Router plays the daemon side,
//! and a TCP echo server stands in for the tunnel listener.

use super::*;
use ed25519_dalek::{Signer, SigningKey};
use std::sync::Arc;

pub(crate) fn test_runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
    let identity =
        fondation_auth::HostIdentity::load_or_create(&dir.join("identity.json")).unwrap();
    let store = Arc::new(fondation_store::FondationStore::open(dir).unwrap());
    let assets = Arc::new(fondation_auth::AssetStore::new(dir.join("assets")).unwrap());
    let reg = Arc::new(fondation_providers::ProviderRegistry::default());
    FondationRuntime::new(identity, store, assets, reg, 0)
}

pub(super) struct TestDevice {
    sign: SigningKey,
    pub(super) noise_priv: Vec<u8>,
    noise_pub: Vec<u8>,
}

impl TestDevice {
    pub(super) fn new(seed: u8) -> Self {
        let kp = snow::Builder::new(NOISE_PARAMS.parse().unwrap())
            .generate_keypair()
            .unwrap();
        Self {
            sign: SigningKey::from_bytes(&[seed; 32]),
            noise_priv: kp.private,
            noise_pub: kp.public,
        }
    }
    pub(super) fn id(&self) -> String {
        certs::device_id(&self.sign.verifying_key().to_bytes())
    }
    pub(super) fn sign_pub(&self) -> Vec<u8> {
        self.sign.verifying_key().to_bytes().to_vec()
    }
    pub(super) fn noise_pub(&self) -> Vec<u8> {
        self.noise_pub.clone()
    }
    pub(super) fn sign_msg(&self, msg: &[u8]) -> Vec<u8> {
        self.sign.sign(msg).to_bytes().to_vec()
    }
    pub(super) fn account_device(&self, verified: bool) -> AccountDevice {
        let sign = self.sign.verifying_key().to_bytes().to_vec();
        AccountDevice {
            id: self.id(),
            name: "Test iPhone".into(),
            platform: "ios".into(),
            approval_code: certs::approval_code(&sign, &self.noise_pub),
            approval_code_v2: certs::approval_code_v2(&sign, &self.noise_pub),
            noise: self.noise_pub.clone(),
            status: "approved".into(),
            verified,
        }
    }
}

async fn echo_server() -> SocketAddr {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = l.accept().await {
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                while let Ok(n) = s.read(&mut buf).await {
                    if n == 0 || s.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
            });
        }
    });
    addr
}

fn frame(kind: u8, sid: u32, payload: &[u8]) -> Vec<u8> {
    let mut v = vec![kind];
    v.extend_from_slice(&sid.to_be_bytes());
    v.extend_from_slice(payload);
    v
}

async fn next_binary(rx: &mut mpsc::UnboundedReceiver<Message>) -> Option<Vec<u8>> {
    loop {
        match tokio::time::timeout(Duration::from_secs(3), rx.recv()).await {
            Ok(Some(Message::Binary(b))) => return Some(b.to_vec()),
            Ok(Some(Message::Text(_))) => return None,
            Ok(Some(_)) => continue,
            _ => return None,
        }
    }
}

#[tokio::test]
async fn approved_device_streams_through_noise_and_unknown_key_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let st = CloudState::load(dir.path());
    *st.tunnel_addr.lock() = Some(echo_server().await);
    let dev = TestDevice::new(9);
    st.devices.lock().insert(dev.id(), dev.account_device(true));

    let (tx, mut rx) = mpsc::unbounded_channel();
    let router = FrameRouter::new(Arc::clone(&rt), Arc::clone(&st), tx);
    let ch = [7u8; 16];
    router
        .on_text(&json!({"type": "open", "channel": hex16(&ch), "device": dev.id()}).to_string())
        .await;

    let prologue = format!("fondation-relay/1\n{}\n{}", host_id_of(&rt), dev.id());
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
    let reply = next_binary(&mut rx).await.expect("handshake reply");
    assert_eq!(&reply[..16], &ch);
    let mut payload = vec![0u8; 256];
    let n = init.read_message(&reply[16..], &mut payload).unwrap();
    let v: Value = serde_json::from_slice(&payload[..n]).unwrap();
    assert_eq!(v["status"], "ok");
    let mut t = init.into_transport_mode().unwrap();

    // OPEN stream 1, then DATA: the echo server answers through the channel.
    for f in [
        frame(FRAME_OPEN, 1, &[]),
        frame(FRAME_DATA, 1, b"GET / HTTP/1.1\r\n\r\n"),
    ] {
        let mut ct = vec![0u8; f.len() + 64];
        let n = t.write_message(&f, &mut ct).unwrap();
        let mut w = ch.to_vec();
        w.extend_from_slice(&ct[..n]);
        router.on_binary(&w).await;
    }
    let back = next_binary(&mut rx).await.expect("data back");
    let mut plain = vec![0u8; back.len()];
    let n = t.read_message(&back[16..], &mut plain).unwrap();
    assert_eq!(plain[0], FRAME_DATA);
    assert_eq!(&plain[5..n], b"GET / HTTP/1.1\r\n\r\n");
    assert_eq!(st.connected.lock().len(), 1);

    // Replaying an old ciphertext kills the channel.
    let f = frame(FRAME_DATA, 1, b"x");
    let mut ct = vec![0u8; 64];
    let n = t.write_message(&f, &mut ct).unwrap();
    let mut w = ch.to_vec();
    w.extend_from_slice(&ct[..n]);
    router.on_binary(&w).await;
    router.on_binary(&w).await;
    assert!(
        router.channels.lock().get(&ch).is_none(),
        "replayed frame must close the channel"
    );

    // A device whose Noise key is not the certified one gets no answer.
    let rogue = TestDevice::new(11);
    let ch2 = [8u8; 16];
    router
        .on_text(&json!({"type": "open", "channel": hex16(&ch2), "device": dev.id()}).to_string())
        .await;
    let prologue = format!("fondation-relay/1\n{}\n{}", host_id_of(&rt), dev.id());
    let mut bad = snow::Builder::new(NOISE_PARAMS.parse().unwrap())
        .local_private_key(&rogue.noise_priv)
        .unwrap()
        .remote_public_key(&st.noise_public)
        .unwrap()
        .prologue(prologue.as_bytes())
        .unwrap()
        .build_initiator()
        .unwrap();
    let mut m1 = vec![0u8; 256];
    let n = bad.write_message(b"{}", &mut m1).unwrap();
    let mut wire = ch2.to_vec();
    wire.extend_from_slice(&m1[..n]);
    router.on_binary(&wire).await;
    assert!(
        next_binary(&mut rx).await.is_none(),
        "rogue key must not get a handshake reply"
    );
    assert!(router.channels.lock().get(&ch2).is_none());
}

/// "Require approval for new devices" no longer asks on the Mac for a device that the account
/// approved (certificate chained to the root, status approved): it proves presence instead.
#[tokio::test]
async fn verified_account_device_needs_no_machine_approval() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let mut settings = rt.store.get_settings().unwrap();
    settings.device_approval = fondation_protocol::DeviceApproval::Always;
    rt.store.save_settings(&settings, 0).unwrap();
    let st = CloudState::load(dir.path());
    let dev = TestDevice::new(21);
    st.devices.lock().insert(dev.id(), dev.account_device(true));
    let (tx, mut rx) = mpsc::unbounded_channel();
    let router = FrameRouter::new(Arc::clone(&rt), Arc::clone(&st), tx);

    let attempt = |ch: [u8; 16]| {
        let rt = Arc::clone(&rt);
        let st = Arc::clone(&st);
        let dev_id = dev.id();
        let priv_key = dev.noise_priv.clone();
        async move {
            let prologue = format!("fondation-relay/1\n{}\n{}", host_id_of(&rt), dev_id);
            let mut init = snow::Builder::new(NOISE_PARAMS.parse().unwrap())
                .local_private_key(&priv_key)
                .unwrap()
                .remote_public_key(&st.noise_public)
                .unwrap()
                .prologue(prologue.as_bytes())
                .unwrap()
                .build_initiator()
                .unwrap();
            let mut m1 = vec![0u8; 256];
            let n = init.write_message(b"{}", &mut m1).unwrap();
            let mut wire = ch.to_vec();
            wire.extend_from_slice(&m1[..n]);
            (init, wire)
        }
    };
    let ch = [1u8; 16];
    router
        .on_text(&json!({"type": "open", "channel": hex16(&ch), "device": dev.id()}).to_string())
        .await;
    let (mut init, wire) = attempt(ch).await;
    router.on_binary(&wire).await;
    let reply = next_binary(&mut rx).await.unwrap();
    let mut p = vec![0u8; 256];
    let n = init.read_message(&reply[16..], &mut p).unwrap();
    let v: Value = serde_json::from_slice(&p[..n]).unwrap();
    assert_eq!(v["status"], "ok", "{v}");
    assert_eq!(v["code"], "");
    // No toast was filed on the Mac, and nothing was added to this machine's list.
    assert!(st.approvals.lock().get(&dev.id()).is_none());
    assert!(!st.config().allowed_devices.contains(&dev.id()));
}

#[test]
fn device_list_age_follows_the_last_pull() {
    let dir = tempfile::tempdir().unwrap();
    let st = CloudState::load(dir.path());
    assert_eq!(st.device_list_age_ms(5_000), None, "never pulled");
    *st.devices_pulled_ms.lock() = Some(1_000);
    assert_eq!(st.device_list_age_ms(5_000), Some(4_000));
}

#[test]
fn certificates_sign_and_verify_like_the_service() {
    let root = SigningKey::from_bytes(&[5u8; 32]);
    let sign = root.verifying_key().to_bytes();
    let id = certs::device_id(&sign);
    let noise = [9u8; 32];
    let sig = root
        .sign(&certs::device_cert(&id, &noise, &sign, &id))
        .to_bytes();
    assert!(certs::verify(
        &sign,
        &certs::device_cert(&id, &noise, &sign, &id),
        &sig
    ));
    assert!(!certs::verify(
        &sign,
        &certs::device_cert(&id, &[1u8; 32], &sign, &id),
        &sig
    ));
}

fn hexs(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// Interop vector for FondationKit's hand-written Noise initiator (AccountNoiseTests.swift).
/// Fixed keys: initiator static [1;32], initiator ephemeral [2;32], responder static [3;32],
/// responder ephemeral [4;32]. Test values only.
#[test]
fn noise_vector_for_swift() {
    let params: snow::params::NoiseParams = NOISE_PARAMS.parse().unwrap();
    let prologue = b"fondation-relay/1\nhost_test\ndev_test";
    let rs_pub = hex_to_vec("5dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef22");
    let mut ini = snow::Builder::new(params.clone())
        .local_private_key(&[1u8; 32])
        .unwrap()
        .remote_public_key(&rs_pub)
        .unwrap()
        .prologue(prologue)
        .unwrap()
        .fixed_ephemeral_key_for_testing_only(&[2u8; 32])
        .build_initiator()
        .unwrap();
    let mut res = snow::Builder::new(params)
        .local_private_key(&[3u8; 32])
        .unwrap()
        .prologue(prologue)
        .unwrap()
        .fixed_ephemeral_key_for_testing_only(&[4u8; 32])
        .build_responder()
        .unwrap();
    let mut m1 = vec![0u8; 512];
    let n1 = ini.write_message(b"hello", &mut m1).unwrap();
    let mut p = vec![0u8; 512];
    let _ = res.read_message(&m1[..n1], &mut p).unwrap();
    let mut m2 = vec![0u8; 512];
    let n2 = res.write_message(b"{\"status\":\"ok\"}", &mut m2).unwrap();
    let mut res_t = res.into_transport_mode().unwrap();
    let mut t3 = vec![0u8; 512];
    let n3 = res_t.write_message(b"ping", &mut t3).unwrap();
    let got = format!(
        "{}|{}|{}",
        hexs(&m1[..n1]),
        hexs(&m2[..n2]),
        hexs(&t3[..n3])
    );
    if std::env::var("PRINT_NOISE_VECTOR").is_ok() {
        println!("NOISE_VECTOR {got}");
    }
    assert_eq!(got, NOISE_VECTOR);
}

fn hex_to_vec(s: &str) -> Vec<u8> {
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}

const NOISE_VECTOR: &str = "ce8d3ad1ccb633ec7b70c17814a5c76ecd029685050d344745ba05870e587d59d5ea48b87c259312e4124f5b8ab09dbabfeeac5b1a722c5a59f272aaf50460067c658a409f5c68769b961a1939cb18a543baa574e386f258f0b34bc3ce9f1439ac5353c1b8|ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10bac34d919c3d6d9886fc17bf82f5c4aa230cdba6620839df791e9ed080152f9|c4ce95c3f9e087bfa9f3440e45c59a8c64548896";

/// Only connections the daemon opened (registered port) or that carry the process secret pass
/// as tunnel requests; a local process that connects to the listener directly does not (M1).
#[tokio::test]
async fn tunnel_listener_marks_only_its_own_connections() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let dir = tempfile::tempdir().unwrap();
    let st = CloudState::load(dir.path());
    let dev = TestDevice::new(11);
    st.devices.lock().insert(dev.id(), dev.account_device(true));
    let guard = Arc::new(crate::local_guard::Guard::new(Some("x".repeat(32)), vec![]));
    let app = axum::Router::new()
        .route(
            "/probe",
            get(
                |d: Option<axum::Extension<crate::local_guard::TunnelDevice>>| async move {
                    format!(
                        "{:?}|{}",
                        crate::local_guard::current_request_auth(),
                        d.map(|axum::Extension(d)| d.id).unwrap_or_default()
                    )
                },
            ),
        )
        .layer(axum::middleware::from_fn_with_state(
            guard,
            crate::local_guard::enforce,
        ))
        .layer(axum::middleware::from_fn_with_state(
            Arc::clone(&st),
            mark_tunnel_peer,
        ));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = axum::serve(l, app.into_make_service_with_connect_info::<SocketAddr>()).await;
    });
    let probe = |register: bool, extra: String| {
        let st = Arc::clone(&st);
        let id = dev.id();
        async move {
            let mut s = tokio::net::TcpStream::connect(addr).await.unwrap();
            let port = s.local_addr().unwrap().port();
            if register {
                st.tunnel_peers.lock().insert(port, id);
            }
            let req = format!(
                "GET /probe HTTP/1.1\r\nHost: 127.0.0.1\r\n{extra}Connection: close\r\n\r\n"
            );
            s.write_all(req.as_bytes()).await.unwrap();
            let mut raw = String::new();
            s.read_to_string(&mut raw).await.unwrap();
            st.tunnel_peers.lock().remove(&port);
            raw.split_once("\r\n\r\n").unwrap().1.to_string()
        }
    };
    assert_eq!(probe(false, String::new()).await, "Some(NoToken)|");
    assert_eq!(
        probe(true, String::new()).await,
        format!("Some(Tunnel)|{}", dev.id())
    );
    let secret = format!(
        "{}: {}\r\n",
        crate::local_guard::TUNNEL_SECRET_HEADER,
        crate::local_guard::tunnel_secret()
    );
    assert_eq!(probe(false, secret).await, "Some(Tunnel)|");
    let wrong = format!(
        "{}: {}\r\n",
        crate::local_guard::TUNNEL_SECRET_HEADER,
        "0".repeat(64)
    );
    assert_eq!(probe(false, wrong).await, "Some(NoToken)|");
}

#[test]
fn hex_parsers_refuse_non_ascii_without_panicking() {
    // Two-byte chars put a char boundary off the 2-byte grid of the hex slices.
    assert_eq!(unhex("éé"), None);
    assert_eq!(unhex("0é"), None);
    assert_eq!(parse_ch(&"é".repeat(16)), None);
    assert_eq!(unhex("0aff"), Some(vec![0x0a, 0xff]));
    assert_eq!(parse_ch(&"00".repeat(16)), Some([0u8; 16]));
}

#[test]
fn account_url_must_be_https_unless_local() {
    use super::link_guard::check_account_url;
    assert!(check_account_url("https://account.fondation.dev").is_ok());
    assert!(check_account_url("http://127.0.0.1:8787").is_ok());
    assert!(check_account_url("http://localhost:8787").is_ok());
    assert!(check_account_url("http://evil.example").is_err());
    assert!(check_account_url("ftp://account.fondation.dev").is_err());
    assert!(check_account_url("not a url").is_err());
}

/// An account service that answers a join request with codes of other keys.
async fn request_server() -> String {
    let app = Router::new().route(
        "/v1/hosts/requests",
        post(|| async {
            Json(json!({
                "request_id": "host_x", "host_token": "fht_test", "status": "pending",
                "code": "0000-0000", "code_v2": "0000-0000-0000-0",
            }))
        }),
    );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    format!("http://{addr}")
}

/// Every local answer gives the codes of this machine's own keys: 13 characters in `code_v2`,
/// and the 8 that apps before them read in `code`.
#[tokio::test]
async fn a_waiting_machine_shows_the_codes_of_its_own_keys() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let st = CloudState::load(dir.path());
    let sign = host_sign_pub(&rt);
    let short = certs::approval_code(&sign, &st.noise_public);
    let long = certs::approval_code_v2(&sign, &st.noise_public);
    assert_eq!((short.len(), long.len()), (9, 16));
    let ctx = || {
        State(Ctx {
            rt: Arc::clone(&rt),
            st: Arc::clone(&st),
        })
    };

    let body = RequestBody {
        account_url: request_server().await,
        address: "a@example.com".into(),
        root_fingerprint: None,
    };
    let query = IdentityQuery {
        purpose: "enroll".into(),
        bound: "dev_x".into(),
    };
    let answers = [
        api_request(ctx(), Json(body)).await.unwrap().0,
        api_status(ctx()).await.0,
        api_identity(ctx(), Query(query)).await.unwrap().0,
    ];
    for v in answers {
        assert_eq!(v["code"], short.as_str(), "{v}");
        assert_eq!(v["code_v2"], long.as_str(), "{v}");
    }
    assert_eq!(st.config().status, "pending");
}
