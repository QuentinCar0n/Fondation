#![allow(dead_code)]
//! An in-process stand-in for the Fondation account service and its relay, plus the daemon side
//! of the Noise_IK channel and of the mux (ACKs and stream pipes), for the offline tests of the
//! Connect path. It speaks what `services/account` and `cloud_relay.rs` speak; the live
//! service is covered by `connect_e2e` (ignored by default).

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ed25519_dalek::{Signer, SigningKey};
use parking_lot::Mutex;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{Notify, mpsc};

pub fn b64(b: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(b)
}
pub fn unb64(s: &str) -> Vec<u8> {
    URL_SAFE_NO_PAD.decode(s).unwrap()
}
pub fn sha(d: &[u8]) -> [u8; 32] {
    Sha256::digest(d).into()
}
fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
pub fn device_id(sign: &[u8]) -> String {
    format!("dev_{}", hex(&sha(sign)[..12]))
}
pub fn host_id(sign: &[u8]) -> String {
    format!("host_{}", hex(&sha(sign)[..12]))
}
pub fn device_cert(id: &str, noise: &[u8], sign: &[u8], issuer: &str) -> Vec<u8> {
    format!(
        "fondation-device-cert/1\ndevice:{id}\nnoise:{}\nsign:{}\nissuer:{issuer}",
        b64(noise),
        b64(sign)
    )
    .into_bytes()
}
pub fn host_cert(id: &str, noise: &[u8], sign: &[u8], issuer: &str) -> Vec<u8> {
    format!(
        "fondation-host-cert/1\nhost:{id}\nnoise:{}\nsign:{}\nissuer:{issuer}",
        b64(noise),
        b64(sign)
    )
    .into_bytes()
}
pub fn pop(purpose: &str, id: &str, nonce: &[u8]) -> Vec<u8> {
    format!("fondation-pop/1\n{purpose}\n{id}\n{}", b64(nonce)).into_bytes()
}

struct ClientDevice {
    id: String,
    noise: Vec<u8>,
    sign: Vec<u8>,
}

struct Inner {
    /// The account root (signing key, noise public key): swappable, to play a service that
    /// changes the root.
    root: Mutex<(SigningKey, Vec<u8>)>,
    account_id: Mutex<String>,
    verify_calls: AtomicUsize,
    login_attempts: AtomicUsize,
    relay_tokens: Mutex<Vec<String>>,
    refuse_logins: AtomicBool,
    closes_seen: AtomicUsize,
    devices_delay_ms: AtomicUsize,
    arm_switch: AtomicBool,
    fail_devices: AtomicBool,
    logouts: AtomicUsize,
    device_names: Mutex<Vec<String>>,
    host_sign: SigningKey,
    host_noise: snow::Keypair,
    daemon_addr: SocketAddr,
    client: Mutex<Option<ClientDevice>>,
    approved: AtomicBool,
    /// Frames the fake "daemon" saw: ACKs received from the client and the largest count in them.
    acks: AtomicUsize,
    last_ack: Mutex<u64>,
    links: AtomicUsize,
    live_links: AtomicUsize,
    kill: Notify,
    /// Number of garbage ciphertexts to inject after the next handshake.
    garbage: AtomicUsize,
    forge_host_noise: AtomicBool,
    /// The machine answers `approval_required` to the next handshakes.
    require_approval: AtomicBool,
    pushes: Mutex<Vec<Value>>,
    hello: Mutex<Vec<Value>>,
    /// Account calls to answer 401, as when the access token died early.
    refuse_access: AtomicUsize,
    avatar: Mutex<Vec<u8>>,
    /// Devices that wait for approval, machines that ask to join and link codes, as the service
    /// lists them; and what the client asked for, by path.
    waiting: Mutex<Waiting>,
    asked: Mutex<Vec<(String, Value)>>,
}

#[derive(Default)]
struct Waiting {
    devices: Vec<Value>,
    requests: Vec<Value>,
    links: std::collections::HashMap<String, Value>,
    fail_hosts: Option<(u16, Value)>,
}

pub struct FakeConnect {
    pub url: String,
    inner: Arc<Inner>,
}

impl FakeConnect {
    /// `daemon_addr`: where the fake daemon pipes mux streams (a listener that accepts the
    /// requests of a paired device without a token, like the daemon's tunnel listener).
    pub async fn start(daemon_addr: SocketAddr) -> Self {
        let root = SigningKey::from_bytes(&rand::random());
        let host_sign = SigningKey::from_bytes(&rand::random());
        let host_noise = snow::Builder::new("Noise_IK_25519_ChaChaPoly_SHA256".parse().unwrap())
            .generate_keypair()
            .unwrap();
        let root_noise = snow::Builder::new("Noise_IK_25519_ChaChaPoly_SHA256".parse().unwrap())
            .generate_keypair()
            .unwrap();
        let inner = Arc::new(Inner {
            root: Mutex::new((root, root_noise.public)),
            account_id: Mutex::new("acc_1".into()),
            verify_calls: AtomicUsize::new(0),
            login_attempts: AtomicUsize::new(0),
            relay_tokens: Mutex::default(),
            refuse_logins: AtomicBool::new(false),
            closes_seen: AtomicUsize::new(0),
            devices_delay_ms: AtomicUsize::new(0),
            arm_switch: AtomicBool::new(false),
            fail_devices: AtomicBool::new(false),
            logouts: AtomicUsize::new(0),
            device_names: Mutex::new(Vec::new()),
            host_sign,
            host_noise,
            daemon_addr,
            client: Mutex::new(None),
            approved: AtomicBool::new(false),
            acks: AtomicUsize::new(0),
            last_ack: Mutex::new(0),
            links: AtomicUsize::new(0),
            live_links: AtomicUsize::new(0),
            kill: Notify::new(),
            garbage: AtomicUsize::new(0),
            forge_host_noise: AtomicBool::new(false),
            require_approval: AtomicBool::new(false),
            pushes: Mutex::new(Vec::new()),
            hello: Mutex::new(Vec::new()),
            refuse_access: AtomicUsize::new(0),
            avatar: Mutex::new(Vec::new()),
            waiting: Mutex::default(),
            asked: Mutex::new(Vec::new()),
        });
        let app = Router::new()
            .route("/v1/auth/email/start", post(|| async { Json(json!({})) }))
            .route("/v1/auth/email/verify", post(verify))
            .route("/v1/auth/refresh", post(refresh))
            .route("/v1/devices", get(devices))
            .route("/v1/auth/logout", post(logout))
            .route("/v1/hosts", get(hosts))
            .route("/v1/devices/push-token", post(push))
            .route("/v1/relay/connect", get(relay))
            .route("/v1/account", get(account).patch(rename_account))
            .route("/v1/account/avatar", get(get_avatar).put(put_avatar))
            .route(
                "/v1/auth/providers",
                get(|| async {
                    Json(json!({"email": true, "apple": false, "github": true, "passkey": false}))
                }),
            )
            .route("/v1/auth/exchange", post(exchange))
            .route("/v1/devices/name", post(rename_device))
            .route("/v1/devices/{id}/{verb}", post(on_record))
            .route("/v1/host-requests", get(requests))
            .route("/v1/host-requests/{id}/{verb}", post(on_record))
            .route("/v1/host-links/{id}", get(link))
            .route("/v1/host-links/{id}/{verb}", post(on_record))
            .route("/v1/hosts/{id}", axum::routing::delete(deregister))
            .with_state(Arc::clone(&inner));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        Self {
            url: format!("http://{addr}"),
            inner,
        }
    }

    /// A phone that signed in and waits.
    pub fn add_waiting_device(&self, d: Value) {
        self.inner.waiting.lock().devices = vec![d];
    }
    /// A machine that asks to join, also reachable by the code of `fondationd connect link`.
    pub fn add_waiting_host(&self, code: &str, h: Value) {
        let mut w = self.inner.waiting.lock();
        w.links.insert(code.into(), h.clone());
        w.requests = vec![h];
    }
    pub fn fail_hosts(&self, status: u16, body: Value) {
        self.inner.waiting.lock().fail_hosts = Some((status, body));
    }
    /// The bodies the client sent to a path, in order.
    pub fn asked(&self, path: &str) -> Vec<Value> {
        let all = self.inner.asked.lock();
        let mine = all.iter().filter(|(p, _)| p == path);
        mine.map(|(_, b)| b.clone()).collect()
    }
    /// Id and signing key of the device that signed in.
    pub fn client_device(&self) -> (String, Vec<u8>) {
        let c = self.inner.client.lock();
        let c = c.as_ref().expect("a device signed in");
        (c.id.clone(), c.sign.clone())
    }

    /// The next `n` calls of `/v1/account` answer 401.
    pub fn refuse_access(&self, n: usize) {
        self.inner.refuse_access.store(n, SeqCst);
    }

    pub fn host_id(&self) -> String {
        host_id(&self.inner.host_sign.verifying_key().to_bytes())
    }
    pub fn links(&self) -> usize {
        self.inner.links.load(SeqCst)
    }
    pub fn live_links(&self) -> usize {
        self.inner.live_links.load(SeqCst)
    }
    pub fn acks(&self) -> usize {
        self.inner.acks.load(SeqCst)
    }
    pub fn last_ack(&self) -> u64 {
        *self.inner.last_ack.lock()
    }
    pub fn kill_links(&self) {
        self.inner.kill.notify_waiters();
    }
    pub fn inject_garbage(&self, n: usize) {
        self.inner.garbage.store(n, SeqCst);
    }
    pub fn forge_host_noise(&self) {
        self.inner.forge_host_noise.store(true, SeqCst);
    }
    /// The service starts naming another root (and certifies the host with it).
    pub fn switch_root(&self) {
        let k = SigningKey::from_bytes(&rand::random());
        *self.inner.root.lock() = (k, vec![5u8; 32]);
    }
    /// A different account: new id and a new root.
    pub fn new_account(&self) {
        self.switch_root();
        *self.inner.account_id.lock() = "acc_2".into();
    }
    /// The machine wants this device approved: handshakes answer `approval_required`.
    pub fn require_approval(&self, on: bool) {
        self.inner.require_approval.store(on, SeqCst);
    }
    pub fn refuse_logins(&self, on: bool) {
        self.inner.refuse_logins.store(on, SeqCst);
    }
    pub fn verify_calls(&self) -> usize {
        self.inner.verify_calls.load(SeqCst)
    }
    /// The access tokens the relay was shown.
    pub fn relay_tokens(&self) -> Vec<String> {
        self.inner.relay_tokens.lock().clone()
    }
    pub fn login_attempts(&self) -> usize {
        self.inner.login_attempts.load(SeqCst)
    }
    /// `GET /v1/devices` answers (with the state of the moment of the request) after this long.
    pub fn delay_devices(&self, ms: usize) {
        self.inner.devices_delay_ms.store(ms, SeqCst);
    }
    /// The next sign-in lands on another account with another root.
    pub fn arm_new_account(&self) {
        self.inner.arm_switch.store(true, SeqCst);
    }
    pub fn fail_devices(&self, on: bool) {
        self.inner.fail_devices.store(on, SeqCst);
    }
    pub fn logouts(&self) -> usize {
        self.inner.logouts.load(SeqCst)
    }
    pub fn device_names(&self) -> Vec<String> {
        self.inner.device_names.lock().clone()
    }
    pub fn closes_seen(&self) -> usize {
        self.inner.closes_seen.load(SeqCst)
    }
    pub fn pushes(&self) -> Vec<Value> {
        self.inner.pushes.lock().clone()
    }
    pub fn hellos(&self) -> Vec<Value> {
        self.inner.hello.lock().clone()
    }
}

fn session(i: &Inner, status: &str, n: u64) -> Value {
    let c = i.client.lock();
    json!({
        "access_token": format!("access-{n}"), "refresh_token": "refresh", "expires_in": 900,
        "account_id": i.account_id.lock().clone(), "device_id": c.as_ref().map(|c| c.id.clone()).unwrap_or_default(),
        "device_status": status,
    })
}

async fn verify(State(i): State<Arc<Inner>>, Json(b): Json<Value>) -> impl IntoResponse {
    i.verify_calls.fetch_add(1, SeqCst);
    if i.arm_switch.swap(false, SeqCst) {
        *i.root.lock() = (SigningKey::from_bytes(&rand::random()), vec![5u8; 32]);
        *i.account_id.lock() = "acc_2".into();
    }
    i.device_names
        .lock()
        .push(b["device"]["name"].as_str().unwrap_or_default().to_string());
    let d = &b["device"];
    let sign = unb64(d["sign_pub"].as_str().unwrap());
    let noise = unb64(d["noise_pub"].as_str().unwrap());
    let id = device_id(&sign);
    // The proof of possession is bound to "<email>:<code>", or to the token of the link.
    let credential = match b["token"].as_str() {
        Some(token) => token.to_string(),
        None => format!(
            "{}:{}",
            b["email"].as_str().unwrap(),
            b["code"].as_str().unwrap().replace(' ', "")
        ),
    };
    let known = b["code"] == "1234 5678" || b["token"] == "mail-token";
    let msg = pop("signin", &id, &sha(credential.as_bytes()));
    let vk = ed25519_dalek::VerifyingKey::from_bytes(&sign.clone().try_into().unwrap()).unwrap();
    let sig = ed25519_dalek::Signature::from_slice(&unb64(d["pop_sig"].as_str().unwrap())).unwrap();
    if vk.verify_strict(&msg, &sig).is_err() || !known {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"error":{"code":"bad_code","message":"Wrong code."}})),
        )
            .into_response();
    }
    *i.client.lock() = Some(ClientDevice { id, noise, sign });
    let status = if i.approved.load(SeqCst) {
        "approved"
    } else {
        "pending"
    };
    Json(session(&i, status, 1)).into_response()
}

/// GitHub's one-time code. Same checks as the e-mail, bound to the code.
async fn exchange(State(i): State<Arc<Inner>>, Json(b): Json<Value>) -> impl IntoResponse {
    let code = b["code"].clone();
    if code != "gh-code" {
        return (
            StatusCode::BAD_REQUEST,
            [("x-request-id", "req-7")],
            Json(json!({"error":{"code":"bad_code","message":"This sign-in expired."}})),
        )
            .into_response();
    }
    let as_token = json!({"token": "mail-token", "device": b["device"]});
    let d = &b["device"];
    let sign = unb64(d["sign_pub"].as_str().unwrap());
    let msg = pop("signin", &device_id(&sign), &sha(b"gh-code"));
    let vk = ed25519_dalek::VerifyingKey::from_bytes(&sign.clone().try_into().unwrap()).unwrap();
    let sig = ed25519_dalek::Signature::from_slice(&unb64(d["pop_sig"].as_str().unwrap())).unwrap();
    assert!(
        vk.verify_strict(&msg, &sig).is_ok(),
        "proof bound to the code"
    );
    let noise = unb64(as_token["device"]["noise_pub"].as_str().unwrap());
    *i.client.lock() = Some(ClientDevice {
        id: device_id(&sign),
        noise,
        sign,
    });
    Json(session(&i, "pending", 1)).into_response()
}

async fn rename_device(State(i): State<Arc<Inner>>, Json(b): Json<Value>) -> impl IntoResponse {
    i.asked.lock().push(("/v1/devices/name".into(), b));
    Json(json!({}))
}

async fn on_record(
    State(i): State<Arc<Inner>>,
    uri: axum::http::Uri,
    h: HeaderMap,
    Json(b): Json<Value>,
) -> impl IntoResponse {
    if !authed(&h) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    i.asked.lock().push((uri.path().into(), b));
    Json(json!({})).into_response()
}

async fn requests(State(i): State<Arc<Inner>>) -> impl IntoResponse {
    Json(json!({"requests": i.waiting.lock().requests}))
}

async fn link(State(i): State<Arc<Inner>>, Path(code): Path<String>) -> impl IntoResponse {
    match i.waiting.lock().links.get(&code) {
        Some(h) => Json(h.clone()).into_response(),
        None => (
            StatusCode::NOT_FOUND,
            Json(json!({"error":{"code":"not_found","message":"No machine shows this code."}})),
        )
            .into_response(),
    }
}

async fn deregister(State(i): State<Arc<Inner>>, uri: axum::http::Uri) -> impl IntoResponse {
    i.asked.lock().push((uri.path().into(), Value::Null));
    StatusCode::NO_CONTENT
}

async fn refresh(State(i): State<Arc<Inner>>, Json(b): Json<Value>) -> impl IntoResponse {
    if b["refresh_token"] != "refresh" {
        return (StatusCode::UNAUTHORIZED, Json(json!({}))).into_response();
    }
    i.approved.store(true, SeqCst);
    Json(session(&i, "approved", 2)).into_response()
}

fn authed(h: &HeaderMap) -> bool {
    h.get("authorization")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.starts_with("Bearer access-"))
}

fn entry(id: &str, noise: &[u8], sign: &[u8], issuer: &str, sig: &[u8]) -> Value {
    json!({"id": id, "status": "approved", "issuer": issuer, "noise_pub": b64(noise),
           "sign_pub": b64(sign), "cert_sig": b64(sig)})
}

async fn logout(State(i): State<Arc<Inner>>) -> impl IntoResponse {
    i.logouts.fetch_add(1, SeqCst);
    StatusCode::NO_CONTENT
}

async fn devices(State(i): State<Arc<Inner>>, h: HeaderMap) -> impl IntoResponse {
    if !authed(&h) {
        return (StatusCode::UNAUTHORIZED, Json(json!({}))).into_response();
    }
    let (root, root_noise_pub) = i.root.lock().clone();
    let root_sign = root.verifying_key().to_bytes();
    let root_id = device_id(&root_sign);
    let mut list = vec![entry(
        &root_id,
        &root_noise_pub,
        &root_sign,
        &root_id,
        &root
            .sign(&device_cert(
                &root_id,
                &root_noise_pub,
                &root_sign,
                &root_id,
            ))
            .to_bytes(),
    )];
    if i.approved.load(SeqCst)
        && let Some(c) = i.client.lock().as_ref()
    {
        let sig = root.sign(&device_cert(&c.id, &c.noise, &c.sign, &root_id));
        let mut e = entry(&c.id, &c.noise, &c.sign, &root_id, &sig.to_bytes());
        e["is_current"] = json!(true);
        e["name"] = json!(i.device_names.lock().last());
        list.push(e);
        list.extend(i.waiting.lock().devices.iter().cloned());
    }
    let delay = i.devices_delay_ms.load(SeqCst);
    if delay > 0 {
        tokio::time::sleep(std::time::Duration::from_millis(delay as u64)).await;
    }
    if i.fail_devices.load(SeqCst) {
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    }
    Json(json!({"root_device_id": root_id, "devices": list})).into_response()
}

async fn hosts(State(i): State<Arc<Inner>>, h: HeaderMap) -> impl IntoResponse {
    if !authed(&h) {
        return (StatusCode::UNAUTHORIZED, Json(json!({}))).into_response();
    }
    if !i.approved.load(SeqCst) {
        return (
            StatusCode::FORBIDDEN,
            Json(json!({"error":{"code":"device_pending","message":"Approve this device."}})),
        )
            .into_response();
    }
    if let Some((status, body)) = i.waiting.lock().fail_hosts.clone() {
        return (StatusCode::from_u16(status).unwrap(), Json(body)).into_response();
    }
    let root = i.root.lock().0.clone();
    let root_id = device_id(&root.verifying_key().to_bytes());
    let sign = i.host_sign.verifying_key().to_bytes();
    let id = host_id(&sign);
    let sig = root.sign(&host_cert(&id, &i.host_noise.public, &sign, &root_id));
    let shown_noise = if i.forge_host_noise.load(SeqCst) {
        vec![9u8; 32]
    } else {
        i.host_noise.public.clone()
    };
    Json(json!({"hosts": [{
        "id": id, "name": "fake-host", "online": true, "issuer": root_id,
        "noise_pub": b64(&shown_noise), "sign_pub": b64(&sign), "cert_sig": b64(&sig.to_bytes()), "os": "linux", "approved_at": "2026-12-23T10:11:12Z",
    }], "host_limit": 5, "hosts_used": 1}))
    .into_response()
}

async fn push(
    State(i): State<Arc<Inner>>,
    h: HeaderMap,
    Json(b): Json<Value>,
) -> impl IntoResponse {
    if !authed(&h) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    i.pushes.lock().push(b);
    Json(json!({"saved": true})).into_response()
}

async fn account(State(i): State<Arc<Inner>>, h: HeaderMap) -> impl IntoResponse {
    let refused = i
        .refuse_access
        .try_update(SeqCst, SeqCst, |n| n.checked_sub(1))
        .is_ok();
    if refused || !authed(&h) {
        return (StatusCode::UNAUTHORIZED, Json(json!({}))).into_response();
    }
    let device = i.client.lock().as_ref().map(|c| c.id.clone());
    let status = if i.approved.load(SeqCst) {
        "approved"
    } else {
        "pending"
    };
    Json(json!({
        "id": i.account_id.lock().clone(), "display_name": "Tester", "email": "tester@fondation-test.invalid",
        "root_device_id": device_id(&i.root.lock().0.verifying_key().to_bytes()),
        "root_fingerprint": "from-the-service", "plan": "",
        "identities": [{"id": "i1", "provider": "github", "label": "tester", "email": ""}],
        "device": {"id": device, "status": status},
        "avatar": {"etag": "e1", "url": "/v1/account/avatar"},
    }))
    .into_response()
}

async fn rename_account(h: HeaderMap, Json(b): Json<Value>) -> impl IntoResponse {
    if !authed(&h) {
        return (StatusCode::UNAUTHORIZED, Json(json!({}))).into_response();
    }
    if b["name"] == "" {
        let e = json!({"error": {"code": "name_empty", "message": "Give a name."}});
        return (StatusCode::BAD_REQUEST, Json(e)).into_response();
    }
    Json(b).into_response()
}

async fn put_avatar(
    State(i): State<Arc<Inner>>,
    h: HeaderMap,
    b: axum::body::Bytes,
) -> impl IntoResponse {
    if !authed(&h) || h.get("content-type").is_none_or(|v| v != "image/png") {
        return StatusCode::UNAUTHORIZED;
    }
    *i.avatar.lock() = b.to_vec();
    StatusCode::NO_CONTENT
}

async fn get_avatar(State(i): State<Arc<Inner>>) -> impl IntoResponse {
    i.avatar.lock().clone()
}

async fn relay(
    State(i): State<Arc<Inner>>,
    Query(q): Query<std::collections::HashMap<String, String>>,
    ws: WebSocketUpgrade,
) -> impl IntoResponse {
    let host = q.get("host").cloned().unwrap_or_default();
    ws.on_upgrade(move |socket| async move {
        i.live_links.fetch_add(1, SeqCst);
        run_link(&i, socket, &host).await;
        i.live_links.fetch_sub(1, SeqCst);
    })
}

async fn run_link(i: &Arc<Inner>, mut ws: WebSocket, host: &str) {
    let nonce: [u8; 32] = rand::random();
    let _ = ws
        .send(Message::Text(
            json!({"type":"challenge","nonce":b64(&nonce)})
                .to_string()
                .into(),
        ))
        .await;
    let Some(Ok(Message::Text(auth))) = ws.recv().await else {
        return;
    };
    let auth: Value = serde_json::from_str(&auth).unwrap();
    let token = auth["token"].as_str().unwrap_or_default();
    i.relay_tokens.lock().push(token.into());
    let (cid, csign, cnoise) = {
        let c = i.client.lock();
        let Some(c) = c.as_ref() else { return };
        (c.id.clone(), c.sign.clone(), c.noise.clone())
    };
    let vk = ed25519_dalek::VerifyingKey::from_bytes(&csign.clone().try_into().unwrap()).unwrap();
    let sig =
        ed25519_dalek::Signature::from_slice(&unb64(auth["sig"].as_str().unwrap_or(""))).unwrap();
    i.login_attempts.fetch_add(1, SeqCst);
    let good = !i.refuse_logins.load(SeqCst)
        && auth["type"] == "auth"
        && auth["token"]
            .as_str()
            .is_some_and(|t| t.starts_with("access-"))
        && vk
            .verify_strict(&pop("relay-device", &cid, &nonce), &sig)
            .is_ok();
    if !good || host != host_id(&i.host_sign.verifying_key().to_bytes()) {
        let _ = ws
            .send(Message::Text(
                json!({"type":"error","code":"auth_invalid"})
                    .to_string()
                    .into(),
            ))
            .await;
        return;
    }
    let _ = ws
        .send(Message::Text(json!({"type":"ready"}).to_string().into()))
        .await;

    // Noise_IK responder, as `answer_handshake` in the daemon.
    let Some(Ok(Message::Binary(m1))) = ws.recv().await else {
        return;
    };
    let prologue = format!("fondation-relay/1\n{host}\n{cid}");
    let mut hs = snow::Builder::new("Noise_IK_25519_ChaChaPoly_SHA256".parse().unwrap())
        .local_private_key(&i.host_noise.private)
        .unwrap()
        .prologue(prologue.as_bytes())
        .unwrap()
        .build_responder()
        .unwrap();
    let mut payload = vec![0u8; m1.len()];
    let n = hs.read_message(&m1, &mut payload).unwrap();
    assert_eq!(hs.get_remote_static().unwrap(), &cnoise[..]);
    let hello: Value = serde_json::from_slice(&payload[..n]).unwrap();
    i.hello.lock().push(hello);
    i.links.fetch_add(1, SeqCst);
    let approval = i.require_approval.load(SeqCst);
    let reply = if approval {
        json!({"status":"approval_required","code":"AB12"}).to_string()
    } else {
        json!({"status":"ok","mux":2,"session":hex(&rand::random::<[u8;16]>()),
                       "resumed":false,"rx":0,"host":"fake-host"})
        .to_string()
    };
    let mut out = vec![0u8; reply.len() + 128];
    let n = hs.write_message(reply.as_bytes(), &mut out).unwrap();
    let _ = ws.send(Message::Binary(out[..n].to_vec().into())).await;
    if approval {
        return;
    }
    let mut t = hs.into_transport_mode().unwrap();

    for _ in 0..i.garbage.swap(0, SeqCst) {
        let _ = ws.send(Message::Binary(vec![0xAB; 40].into())).await;
    }

    // The mux: one TCP pipe to the daemon per stream.
    // Control frames (ACK, CLOSE) are unbounded; stream data is bounded, so a stream nobody
    // drains cannot queue the whole response ahead of everything else (the daemon's window does
    // that job with a real peer).
    let (frame_tx, mut frame_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let (data_tx, mut data_rx) = mpsc::channel::<Vec<u8>>(32);
    let mut streams: std::collections::HashMap<u32, mpsc::UnboundedSender<Vec<u8>>> =
        Default::default();
    // Set when the client closes a stream: the fake stops reading that stream's daemon side.
    let mut stops: std::collections::HashMap<u32, Arc<AtomicBool>> = Default::default();
    let mut rx_count = 0u64;
    let mut since_ack = 0u32;
    // The daemon's window: data waits while this much is not acknowledged.
    const WINDOW: usize = 8 << 20;
    let mut unacked: std::collections::VecDeque<(u64, usize)> = Default::default();
    let mut unacked_bytes = 0usize;
    let mut tx_seq = 0u64;
    let seal = |t: &mut snow::TransportState, plain: &[u8]| {
        let mut buf = vec![0u8; plain.len() + 64];
        let n = t.write_message(plain, &mut buf).unwrap();
        buf.truncate(n);
        Message::Binary(buf.into())
    };
    loop {
        tokio::select! {
            _ = i.kill.notified() => return,
            out = data_rx.recv(), if unacked_bytes < WINDOW => {
                let Some(plain) = out else { return };
                tx_seq += 1;
                unacked.push_back((tx_seq, plain.len()));
                unacked_bytes += plain.len();
                if ws.send(seal(&mut t, &plain)).await.is_err() { return }
            }
            out = frame_rx.recv() => {
                let Some(plain) = out else { return };
                if ws.send(seal(&mut t, &plain)).await.is_err() { return }
            }
            msg = ws.recv() => {
                let Some(Ok(Message::Binary(ct))) = msg else {
                    if matches!(msg, Some(Ok(Message::Close(_))) | None | Some(Err(_))) { return }
                    continue
                };
                let mut buf = vec![0u8; ct.len()];
                let Ok(n) = t.read_message(&ct, &mut buf) else { return };
                buf.truncate(n);
                let kind = buf[0];
                let sid = u32::from_be_bytes(buf[1..5].try_into().unwrap());
                if kind == 5 {
                    i.acks.fetch_add(1, SeqCst);
                    let upto = u64::from_be_bytes(buf[5..13].try_into().unwrap());
                    *i.last_ack.lock() = upto;
                    while unacked.front().is_some_and(|(s, _)| *s <= upto) {
                        unacked_bytes -= unacked.pop_front().map_or(0, |(_, n)| n);
                    }
                    continue;
                }
                rx_count += 1;
                since_ack += 1;
                match kind {
                    1 => {
                        let Ok(tcp) = tokio::net::TcpStream::connect(i.daemon_addr).await else {
                            let mut f = vec![3u8]; f.extend_from_slice(&sid.to_be_bytes());
                            let _ = data_tx.send(f).await;
                            continue;
                        };
                        let (mut rd, mut wr) = tcp.into_split();
                        let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
                        streams.insert(sid, tx);
                        let stop = Arc::new(AtomicBool::new(false));
                        stops.insert(sid, Arc::clone(&stop));
                        tokio::spawn(async move {
                            while let Some(c) = rx.recv().await {
                                if wr.write_all(&c).await.is_err() { break }
                            }
                            let _ = wr.shutdown().await;
                        });
                        let ftx = data_tx.clone();
                        tokio::spawn(async move {
                            let mut b = vec![0u8; 16 * 1024];
                            loop {
                                if stop.load(SeqCst) {
                                    return;
                                }
                                match rd.read(&mut b).await {
                                    Ok(0) | Err(_) => break,
                                    Ok(n) => {
                                        let mut f = vec![2u8];
                                        f.extend_from_slice(&sid.to_be_bytes());
                                        f.extend_from_slice(&b[..n]);
                                        if ftx.send(f).await.is_err() { return }
                                    }
                                }
                            }
                            let mut f = vec![3u8];
                            f.extend_from_slice(&sid.to_be_bytes());
                            let _ = ftx.send(f).await;
                        });
                    }
                    2 => { if let Some(tx) = streams.get(&sid) { let _ = tx.send(buf[5..].to_vec()); } }
                    3 => {
                        i.closes_seen.fetch_add(1, SeqCst);
                        streams.remove(&sid);
                        if let Some(stop) = stops.remove(&sid) {
                            stop.store(true, SeqCst);
                        }
                    }
                    _ => {}
                }
                if since_ack >= 32 {
                    since_ack = 0;
                    let mut f = vec![5u8, 0, 0, 0, 0];
                    f.extend_from_slice(&rx_count.to_be_bytes());
                    let _ = frame_tx.send(f);
                }
            }
        }
    }
}
