//! Fondation Connect on the daemon side (T3 parity: "T3 Connect").
//!
//! The daemon joins the user's account as a host, keeps one outbound WebSocket to the relay
//! of the account service, and answers Noise_IK handshakes from the user's devices. After
//! the handshake every frame is end-to-end encrypted: the relay only copies ciphertext.
//! Inside the Noise channel, a tiny stream multiplexer carries raw TCP streams to a private
//! loopback listener that serves the normal daemon router (minus `/api/cloud/*`), so HTTP,
//! SSE and WebSockets work unchanged through the relay.
//!
//! Trust: a device is accepted only if its certificate chains (Ed25519) to the account root
//! that this daemon pinned when it was linked, and if its Noise static key matches that
//! certificate. A compromised cloud cannot mint such a certificate.
//!
//! Off by default: nothing connects until the person links the machine and turns the
//! setting on.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{Notify, mpsc};
use tokio_tungstenite::tungstenite::Message;
use tracing::{info, warn};

use crate::cloud_certs as certs;
use crate::{FondationRuntime, device_approval, now_ms};

pub const NOISE_PARAMS: &str = "Noise_IK_25519_ChaChaPoly_SHA256";
const FRAME_OPEN: u8 = 1;
const FRAME_DATA: u8 = 2;
const FRAME_CLOSE: u8 = 3;
const FRAME_CONTROL: u8 = 4;
const CHUNK: usize = 16 * 1024;

/// Persisted link state (`<data-dir>/cloud.json`, mode 0600). Holds the host credential.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CloudConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub account_url: String,
    #[serde(default)]
    pub host_token: Option<String>,
    #[serde(default)]
    pub account_id: Option<String>,
    #[serde(default)]
    pub root_device_id: Option<String>,
    #[serde(default)]
    pub root_sign_pub: Option<String>,
    #[serde(default)]
    pub expected_root_fingerprint: Option<String>,
    /// unlinked | pending | linked | rejected | revoked
    #[serde(default = "unlinked")]
    pub status: String,
    #[serde(default)]
    pub request_address: Option<String>,
    #[serde(default)]
    pub request_expires_ms: Option<i64>,
    #[serde(default)]
    pub linked_ms: Option<i64>,
    /// Devices approved on this machine (Require approval for new devices).
    #[serde(default)]
    pub allowed_devices: Vec<String>,
}

fn unlinked() -> String {
    "unlinked".into()
}

#[derive(Debug, Clone, Serialize)]
pub struct AccountDevice {
    pub id: String,
    pub name: String,
    pub platform: String,
    #[serde(skip)]
    pub noise: Vec<u8>,
    #[serde(skip)]
    pub sign: Vec<u8>,
    pub approval_code: String,
    pub status: String,
    pub verified: bool,
}

struct Pending {
    request_id: String,
}

/// Process-wide Fondation Connect state of one daemon.
pub struct CloudState {
    data_dir: PathBuf,
    cfg: Mutex<CloudConfig>,
    relay: Mutex<String>,
    last_error: Mutex<Option<String>>,
    devices: Mutex<HashMap<String, AccountDevice>>,
    connected: Mutex<HashMap<String, (String, i64)>>,
    approvals: Mutex<HashMap<String, Pending>>,
    noise_private: Vec<u8>,
    pub noise_public: Vec<u8>,
    tunnel_addr: Mutex<Option<SocketAddr>>,
    wake: Notify,
    http: reqwest::Client,
}

fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    fondation_auth::write_atomic(path, bytes).map_err(|e| std::io::Error::other(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

impl CloudState {
    pub fn load(data_dir: &Path) -> Arc<Self> {
        let key_path = data_dir.join("cloud_noise.key");
        let (private, public) = match std::fs::read(&key_path) {
            Ok(b) if b.len() == 64 => (b[..32].to_vec(), b[32..].to_vec()),
            _ => {
                let kp = snow::Builder::new(NOISE_PARAMS.parse().expect("noise params"))
                    .generate_keypair()
                    .expect("noise keypair");
                let mut both = kp.private.clone();
                both.extend_from_slice(&kp.public);
                if let Err(e) = write_private(&key_path, &both) {
                    warn!("cloud noise key not saved: {e}");
                }
                (kp.private, kp.public)
            }
        };
        let cfg: CloudConfig = std::fs::read(data_dir.join("cloud.json"))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_else(|| CloudConfig {
                status: unlinked(),
                ..Default::default()
            });
        Arc::new(Self {
            data_dir: data_dir.to_path_buf(),
            cfg: Mutex::new(cfg),
            relay: Mutex::new("disabled".into()),
            last_error: Mutex::new(None),
            devices: Mutex::new(HashMap::new()),
            connected: Mutex::new(HashMap::new()),
            approvals: Mutex::new(HashMap::new()),
            noise_private: private,
            noise_public: public,
            tunnel_addr: Mutex::new(None),
            wake: Notify::new(),
            http: reqwest::Client::builder()
                .timeout(Duration::from_secs(15))
                .build()
                .expect("http client"),
        })
    }

    pub fn config(&self) -> CloudConfig {
        self.cfg.lock().clone()
    }

    fn save(&self, cfg: CloudConfig) {
        if let Ok(bytes) = serde_json::to_vec_pretty(&cfg) {
            if let Err(e) = write_private(&self.data_dir.join("cloud.json"), &bytes) {
                warn!("cloud.json not saved: {e}");
            }
        }
        *self.cfg.lock() = cfg;
        self.wake.notify_waiters();
    }

    fn set_relay(&self, s: &str) {
        *self.relay.lock() = s.into();
    }

    fn set_error(&self, e: Option<String>) {
        *self.last_error.lock() = e;
    }
}

static STATE: OnceLock<Arc<CloudState>> = OnceLock::new();

/// The daemon's Fondation Connect state, created on first use.
pub fn state(rt: &FondationRuntime) -> Arc<CloudState> {
    Arc::clone(STATE.get_or_init(|| CloudState::load(rt.store.data_dir())))
}

fn host_sign_pub(rt: &FondationRuntime) -> Vec<u8> {
    certs::unb64(&rt.identity.public_key_b64()).unwrap_or_default()
}

fn host_id_of(rt: &FondationRuntime) -> String {
    certs::host_id(&host_sign_pub(rt))
}

fn sign(rt: &FondationRuntime, msg: &[u8]) -> String {
    rt.identity.sign(msg)
}

fn machine_name() -> String {
    std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("HOST"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| {
            std::process::Command::new("scutil")
                .args(["--get", "ComputerName"])
                .output()
                .ok()
                .and_then(|o| String::from_utf8(o.stdout).ok())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "This Mac".into())
        })
}

// ── Local HTTP API (never reachable through the relay) ──

#[derive(Clone)]
struct Ctx {
    rt: Arc<FondationRuntime>,
    st: Arc<CloudState>,
}

pub fn cloud_relay_router(rt: Arc<FondationRuntime>) -> Router {
    let st = state(&rt);
    Router::new()
        .route("/api/cloud/status", get(api_status))
        .route("/api/cloud/identity", get(api_identity))
        .route("/api/cloud/link", post(api_link))
        .route("/api/cloud/request", post(api_request))
        .route("/api/cloud/enabled", post(api_enabled))
        .route("/api/cloud/forget", post(api_forget))
        .with_state(Ctx { rt, st })
}

async fn api_status(State(c): State<Ctx>) -> Json<Value> {
    let cfg = c.st.config();
    let devices: Vec<AccountDevice> = c.st.devices.lock().values().cloned().collect();
    let connected: Vec<Value> =
        c.st.connected
            .lock()
            .values()
            .map(|(d, t)| json!({ "device_id": d, "since_ms": t }))
            .collect();
    let root_fpr = cfg
        .root_sign_pub
        .as_deref()
        .and_then(certs::unb64)
        .map(|p| certs::root_fingerprint(&p));
    let code = certs::approval_code(&host_sign_pub(&c.rt), &c.st.noise_public);
    Json(json!({
        "enabled": cfg.enabled,
        "status": cfg.status,
        "account_url": cfg.account_url,
        "account_id": cfg.account_id,
        "host_id": host_id_of(&c.rt),
        "name": machine_name(),
        "relay": c.st.relay.lock().clone(),
        "last_error": c.st.last_error.lock().clone(),
        "root_fingerprint": root_fpr,
        "code": code,
        "request_address": cfg.request_address,
        "request_expires_ms": cfg.request_expires_ms,
        "linked_ms": cfg.linked_ms,
        "devices": devices,
        "connected": connected,
        "allowed_devices": cfg.allowed_devices,
    }))
}

#[derive(Deserialize)]
struct IdentityQuery {
    purpose: String,
    bound: String,
}

/// Public keys and a proof of possession for one of two fixed purposes.
async fn api_identity(
    State(c): State<Ctx>,
    Query(q): Query<IdentityQuery>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if q.purpose != "enroll" && q.purpose != "host-request" {
        return Err((StatusCode::BAD_REQUEST, "Unknown purpose.".into()));
    }
    let id = host_id_of(&c.rt);
    let pop = sign(
        &c.rt,
        &certs::proof_of_possession(&q.purpose, &id, &certs::sha256(q.bound.as_bytes())),
    );
    Ok(Json(json!({
        "host_id": id,
        "name": machine_name(),
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "version": env!("CARGO_PKG_VERSION"),
        "noise_pub": certs::b64(&c.st.noise_public),
        "sign_pub": c.rt.identity.public_key_b64(),
        "pop_sig": pop,
        "code": certs::approval_code(&host_sign_pub(&c.rt), &c.st.noise_public),
    })))
}

#[derive(Deserialize)]
struct LinkBody {
    account_url: String,
    host_token: String,
    root_device_id: String,
    root_sign_pub: String,
}

/// Called by the Mac right after it enrolled this machine: the Mac passes the account root
/// over the local connection, so the daemon pins it without trusting the cloud.
async fn api_link(
    State(c): State<Ctx>,
    Json(b): Json<LinkBody>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let mut cfg = c.st.config();
    cfg.account_url = b.account_url.trim_end_matches('/').to_string();
    cfg.host_token = Some(b.host_token);
    cfg.root_device_id = Some(b.root_device_id);
    cfg.root_sign_pub = Some(b.root_sign_pub);
    cfg.status = "pending".into();
    c.st.save(cfg);
    match refresh(&c.rt, &c.st).await {
        Ok(()) => {
            let mut cfg = c.st.config();
            cfg.enabled = true;
            c.st.save(cfg);
            Ok(Json(json!({ "linked": true })))
        }
        Err(e) => Err((StatusCode::BAD_GATEWAY, e)),
    }
}

#[derive(Deserialize)]
struct RequestBody {
    account_url: String,
    address: String,
    #[serde(default)]
    root_fingerprint: Option<String>,
}

/// `fondationd connect --for <email>` equivalent: files a join request that appears in
/// "Machines waiting to join" on the account's devices.
async fn api_request(
    State(c): State<Ctx>,
    Json(b): Json<RequestBody>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let url = b.account_url.trim_end_matches('/').to_string();
    let address = b.address.trim().to_lowercase();
    let id = host_id_of(&c.rt);
    let pop = sign(
        &c.rt,
        &certs::proof_of_possession("host-request", &id, &certs::sha256(address.as_bytes())),
    );
    let body = json!({
        "address": address,
        "name": machine_name(),
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "version": env!("CARGO_PKG_VERSION"),
        "noise_pub": certs::b64(&c.st.noise_public),
        "sign_pub": c.rt.identity.public_key_b64(),
        "pop_sig": pop,
    });
    let resp =
        c.st.http
            .post(format!("{url}/v1/hosts/requests"))
            .json(&body)
            .send()
            .await
            .map_err(|e| (StatusCode::BAD_GATEWAY, e.to_string()))?;
    let status = resp.status();
    let v: Value = resp.json().await.unwrap_or(Value::Null);
    if !status.is_success() {
        let msg = v["error"]["message"]
            .as_str()
            .unwrap_or("Could not reach Fondation Connect.")
            .to_string();
        return Err((StatusCode::BAD_GATEWAY, msg));
    }
    let mut cfg = c.st.config();
    cfg.account_url = url;
    cfg.host_token = v["host_token"].as_str().map(str::to_string);
    cfg.request_address = Some(address);
    cfg.request_expires_ms = Some(now_ms() + 60 * 60 * 1000);
    cfg.expected_root_fingerprint = b.root_fingerprint.filter(|s| !s.trim().is_empty());
    cfg.root_device_id = None;
    cfg.root_sign_pub = None;
    cfg.status = "pending".into();
    c.st.save(cfg);
    Ok(Json(
        json!({ "status": "pending", "code": v["code"], "request_id": v["request_id"] }),
    ))
}

#[derive(Deserialize)]
struct EnabledBody {
    enabled: bool,
}

async fn api_enabled(State(c): State<Ctx>, Json(b): Json<EnabledBody>) -> Json<Value> {
    let mut cfg = c.st.config();
    cfg.enabled = b.enabled;
    c.st.save(cfg);
    if !b.enabled {
        c.st.set_relay("disabled");
    }
    Json(json!({ "enabled": b.enabled }))
}

/// Forgets the link on this machine only (the account keeps the host until Deregister).
async fn api_forget(State(c): State<Ctx>) -> Json<Value> {
    c.st.save(CloudConfig {
        status: unlinked(),
        ..Default::default()
    });
    c.st.devices.lock().clear();
    c.st.set_relay("disabled");
    Json(json!({ "forgotten": true }))
}

// ── Account sync ──

/// Pulls `/v1/hosts/me`, verifies every certificate against the pinned root and keeps the
/// set of devices allowed to open a Noise channel.
pub async fn refresh(rt: &FondationRuntime, st: &CloudState) -> Result<(), String> {
    let cfg = st.config();
    let token = cfg.host_token.clone().ok_or("Not linked.")?;
    let resp = st
        .http
        .get(format!("{}/v1/hosts/me", cfg.account_url))
        .header("Authorization", format!("Host {token}"))
        .send()
        .await
        .map_err(|e| format!("Could not reach Fondation Connect: {e}"))?;
    let v: Value = resp.json().await.map_err(|e| e.to_string())?;
    let status = v["status"].as_str().unwrap_or("pending").to_string();
    if status != "approved" {
        let mut cfg = st.config();
        if status == "revoked" || status == "rejected" {
            cfg.status = status.clone();
            cfg.enabled = false;
            cfg.host_token = None;
            st.save(cfg);
        }
        return Err(format!("Machine status: {status}"));
    }
    let mut chain: HashMap<String, certs::ChainDevice> = HashMap::new();
    let mut info: HashMap<String, (String, String, String)> = HashMap::new();
    for d in v["devices"].as_array().cloned().unwrap_or_default() {
        let id = d["id"].as_str().unwrap_or_default().to_string();
        let noise = d["noise_pub"]
            .as_str()
            .and_then(certs::unb64)
            .unwrap_or_default();
        let sign_pub = d["sign_pub"]
            .as_str()
            .and_then(certs::unb64)
            .unwrap_or_default();
        let sig = d["cert_sig"]
            .as_str()
            .and_then(certs::unb64)
            .unwrap_or_default();
        let issuer = d["issuer"].as_str().unwrap_or_default().to_string();
        info.insert(
            id.clone(),
            (
                d["name"].as_str().unwrap_or("Device").to_string(),
                d["platform"].as_str().unwrap_or_default().to_string(),
                d["status"].as_str().unwrap_or_default().to_string(),
            ),
        );
        chain.insert(
            id.clone(),
            certs::ChainDevice {
                id,
                noise,
                sign: sign_pub,
                issuer,
                cert_sig: sig,
            },
        );
    }
    let root_id = v["root_device_id"].as_str().unwrap_or_default().to_string();
    let root = chain
        .get(&root_id)
        .ok_or("The account has no root device.")?;
    let mut cfg = st.config();
    match (&cfg.root_sign_pub, &cfg.expected_root_fingerprint) {
        (Some(pinned), _) => {
            if certs::unb64(pinned).as_deref() != Some(root.sign.as_slice())
                || cfg.root_device_id.as_deref() != Some(root_id.as_str())
            {
                return Err("The account root does not match the one this machine trusts.".into());
            }
        }
        (None, Some(fpr)) => {
            if &certs::root_fingerprint(&root.sign) != fpr {
                return Err(
                    "The account fingerprint does not match. Check the command you copied.".into(),
                );
            }
        }
        (None, None) => {} // trust on first use, shown in Settings for comparison
    }
    // The host certificate must come from a device that chains to the root.
    let host_issuer = v["issuer"].as_str().unwrap_or_default();
    let host_sig = v["cert_sig"]
        .as_str()
        .and_then(certs::unb64)
        .unwrap_or_default();
    let host_ok = certs::verify_chain(&chain, host_issuer, &root_id)
        && chain
            .get(host_issuer)
            .map(|i| {
                certs::verify(
                    &i.sign,
                    &certs::host_cert(
                        &host_id_of(rt),
                        &st.noise_public,
                        &host_sign_pub(rt),
                        host_issuer,
                    ),
                    &host_sig,
                )
            })
            .unwrap_or(false);
    if !host_ok {
        return Err("This machine's certificate does not verify.".into());
    }
    let mut devices = HashMap::new();
    for (id, d) in &chain {
        let (name, platform, status) = info.get(id).cloned().unwrap_or_default();
        let verified = certs::verify_chain(&chain, id, &root_id);
        let approval_code = certs::approval_code(&d.sign, &d.noise);
        devices.insert(
            id.clone(),
            AccountDevice {
                id: id.clone(),
                name,
                platform,
                noise: d.noise.clone(),
                sign: d.sign.clone(),
                approval_code,
                status,
                verified,
            },
        );
    }
    *st.devices.lock() = devices;
    if cfg.root_sign_pub.is_none() {
        cfg.root_sign_pub = Some(certs::b64(&root.sign));
        cfg.root_device_id = Some(root_id);
    }
    cfg.account_id = v["account_id"].as_str().map(str::to_string);
    if cfg.status != "linked" {
        cfg.status = "linked".into();
        cfg.linked_ms = Some(now_ms());
    }
    st.save(cfg);
    Ok(())
}

// ── Supervisor ──

/// Starts the private tunnel listener and the relay supervisor. Called once at daemon start.
pub fn spawn(rt: Arc<FondationRuntime>) {
    let st = state(&rt);
    let rt2 = Arc::clone(&rt);
    let st2 = Arc::clone(&st);
    tokio::spawn(async move {
        match tokio::net::TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => {
                let addr = listener.local_addr().ok();
                *st2.tunnel_addr.lock() = addr;
                let app =
                    crate::build_router(rt2).layer(axum::middleware::from_fn(block_cloud_routes));
                let _ = axum::serve(listener, app).await;
            }
            Err(e) => warn!("cloud tunnel listener: {e}"),
        }
    });
    tokio::spawn(async move { supervise(rt, st).await });
}

/// The tunnel never exposes the linking routes to remote devices.
async fn block_cloud_routes(
    req: axum::extract::Request,
    next: axum::middleware::Next,
) -> axum::response::Response {
    if req.uri().path().starts_with("/api/cloud/") {
        return axum::response::IntoResponse::into_response((
            StatusCode::FORBIDDEN,
            "Not available through Fondation Connect.",
        ));
    }
    next.run(req).await
}

async fn supervise(rt: Arc<FondationRuntime>, st: Arc<CloudState>) {
    let mut backoff = 1u64;
    loop {
        let cfg = st.config();
        if cfg.status == "pending" && cfg.host_token.is_some() {
            match refresh(&rt, &st).await {
                Ok(()) => {
                    let mut c = st.config();
                    c.enabled = true;
                    st.save(c);
                    st.set_error(None);
                }
                Err(e) if e.starts_with("Machine status: pending") => {}
                Err(e) => st.set_error(Some(e)),
            }
            let _ = tokio::time::timeout(Duration::from_secs(4), st.wake.notified()).await;
            continue;
        }
        if !(cfg.enabled && cfg.status == "linked" && cfg.host_token.is_some()) {
            st.set_relay("disabled");
            let _ = tokio::time::timeout(Duration::from_secs(30), st.wake.notified()).await;
            continue;
        }
        if let Err(e) = refresh(&rt, &st).await {
            st.set_error(Some(e));
        }
        st.set_relay("connecting");
        match run_session(&rt, &st).await {
            Ok(()) => backoff = 1,
            Err(e) => {
                st.set_error(Some(e.clone()));
                warn!("fondation connect relay: {e}");
            }
        }
        st.set_relay("offline");
        st.connected.lock().clear();
        let jitter = rand::random::<u64>() % 500;
        let _ = tokio::time::timeout(
            Duration::from_millis(backoff * 1000 + jitter),
            st.wake.notified(),
        )
        .await;
        backoff = (backoff * 2).min(60);
    }
}

type Out = mpsc::Sender<Message>;

struct Channel {
    id: [u8; 16],
    device_id: String,
    handshake: Mutex<Option<snow::HandshakeState>>,
    transport: tokio::sync::Mutex<Option<snow::TransportState>>,
    streams: Mutex<HashMap<u32, mpsc::Sender<Vec<u8>>>>,
    out: Out,
}

impl Channel {
    async fn send_frame(&self, kind: u8, stream: u32, payload: &[u8]) -> bool {
        let mut plain = Vec::with_capacity(5 + payload.len());
        plain.push(kind);
        plain.extend_from_slice(&stream.to_be_bytes());
        plain.extend_from_slice(payload);
        let mut guard = self.transport.lock().await;
        let Some(t) = guard.as_mut() else {
            return false;
        };
        let mut buf = vec![0u8; plain.len() + 64];
        let Ok(n) = t.write_message(&plain, &mut buf) else {
            return false;
        };
        let mut frame = Vec::with_capacity(16 + n);
        frame.extend_from_slice(&self.id);
        frame.extend_from_slice(&buf[..n]);
        // Sent under the lock so ciphertexts leave in nonce order.
        self.out.send(Message::Binary(frame.into())).await.is_ok()
    }
}

fn close_msg(ch: &[u8; 16]) -> Message {
    Message::Text(
        json!({ "type": "close", "channel": hex16(ch) })
            .to_string()
            .into(),
    )
}

fn hex16(b: &[u8; 16]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn parse_ch(s: &str) -> Option<[u8; 16]> {
    if s.len() != 32 {
        return None;
    }
    let mut out = [0u8; 16];
    for i in 0..16 {
        out[i] = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(out)
}

/// One relay connection: login, then route frames until it drops.
async fn run_session(rt: &Arc<FondationRuntime>, st: &Arc<CloudState>) -> Result<(), String> {
    let cfg = st.config();
    let token = cfg.host_token.clone().ok_or("Not linked.")?;
    let ws_url = format!(
        "{}/v1/relay/host",
        cfg.account_url.replacen("http", "ws", 1)
    );
    let (ws, _) = tokio_tungstenite::connect_async(&ws_url)
        .await
        .map_err(|e| format!("Relay offline: {e}"))?;
    let (mut sink, mut stream) = ws.split();
    let challenge = match stream.next().await {
        Some(Ok(Message::Text(t))) => {
            serde_json::from_str::<Value>(&t).map_err(|e| e.to_string())?
        }
        _ => return Err("Relay closed during login.".into()),
    };
    let nonce = challenge["nonce"]
        .as_str()
        .and_then(certs::unb64)
        .ok_or("Bad relay challenge.")?;
    let sig = sign(
        rt,
        &certs::proof_of_possession("relay-host", &host_id_of(rt), &nonce),
    );
    sink.send(Message::Text(
        json!({ "type": "auth", "token": token, "sig": sig })
            .to_string()
            .into(),
    ))
    .await
    .map_err(|e| e.to_string())?;
    match stream.next().await {
        Some(Ok(Message::Text(t))) if t.contains("\"ready\"") => {}
        Some(Ok(Message::Text(t))) => return Err(format!("Relay refused this machine: {t}")),
        _ => return Err("Relay closed during login.".into()),
    }
    st.set_relay("online");
    st.set_error(None);
    info!("fondation connect relay online");

    let (tx, mut rx) = mpsc::channel::<Message>(256);
    let writer = tokio::spawn(async move {
        while let Some(m) = rx.recv().await {
            if sink.send(m).await.is_err() {
                break;
            }
        }
    });
    let router = FrameRouter::new(Arc::clone(rt), Arc::clone(st), tx);
    let mut poll = tokio::time::interval(Duration::from_secs(60));
    poll.tick().await;
    let result = loop {
        tokio::select! {
            msg = stream.next() => {
                match msg {
                    Some(Ok(Message::Binary(b))) => router.on_binary(&b).await,
                    Some(Ok(Message::Text(t))) => router.on_text(&t).await,
                    Some(Ok(Message::Ping(_))) | Some(Ok(Message::Pong(_))) => {}
                    Some(Ok(Message::Close(_))) | None => break Ok(()),
                    Some(Ok(_)) => {}
                    Some(Err(e)) => break Err(e.to_string()),
                }
            }
            _ = poll.tick() => {
                let _ = refresh(rt, st).await;
                router.drop_unknown();
                if !st.config().enabled { break Ok(()); }
            }
        }
    };
    writer.abort();
    result
}

/// Routes relay frames to Noise channels. Public for the in-process tests.
pub struct FrameRouter {
    rt: Arc<FondationRuntime>,
    st: Arc<CloudState>,
    out: Out,
    channels: Mutex<HashMap<[u8; 16], Arc<Channel>>>,
}

impl FrameRouter {
    pub fn new(rt: Arc<FondationRuntime>, st: Arc<CloudState>, out: Out) -> Self {
        Self {
            rt,
            st,
            out,
            channels: Mutex::new(HashMap::new()),
        }
    }

    pub async fn on_text(&self, t: &str) {
        let Ok(v) = serde_json::from_str::<Value>(t) else {
            return;
        };
        match v["type"].as_str() {
            Some("open") => {
                let (Some(ch), Some(dev)) = (
                    v["channel"].as_str().and_then(parse_ch),
                    v["device"].as_str(),
                ) else {
                    return;
                };
                let prologue = format!("fondation-relay/1\n{}\n{dev}", host_id_of(&self.rt));
                let hs = snow::Builder::new(NOISE_PARAMS.parse().expect("noise params"))
                    .local_private_key(&self.st.noise_private)
                    .prologue(prologue.as_bytes())
                    .build_responder();
                let Ok(hs) = hs else { return };
                let channel = Arc::new(Channel {
                    id: ch,
                    device_id: dev.to_string(),
                    handshake: Mutex::new(Some(hs)),
                    transport: tokio::sync::Mutex::new(None),
                    streams: Mutex::new(HashMap::new()),
                    out: self.out.clone(),
                });
                self.channels.lock().insert(ch, channel);
            }
            Some("close") => {
                if let Some(ch) = v["channel"].as_str().and_then(parse_ch) {
                    self.channels.lock().remove(&ch);
                    self.st.connected.lock().remove(&hex16(&ch));
                }
            }
            Some("revoked") | Some("devices_changed") => {
                let _ = refresh(&self.rt, &self.st).await;
                self.drop_unknown();
            }
            _ => {}
        }
    }

    /// Closes channels of devices that are no longer approved on the account.
    pub fn drop_unknown(&self) {
        let devices = self.st.devices.lock().clone();
        let mut gone = vec![];
        self.channels.lock().retain(|ch, c| {
            let ok = devices
                .get(&c.device_id)
                .map(|d| d.verified && d.status == "approved")
                .unwrap_or(false);
            if !ok {
                gone.push(*ch);
            }
            ok
        });
        for ch in gone {
            self.st.connected.lock().remove(&hex16(&ch));
            let _ = self.out.try_send(close_msg(&ch));
        }
    }

    pub async fn on_binary(&self, b: &[u8]) {
        if b.len() < 16 {
            return;
        }
        let mut ch = [0u8; 16];
        ch.copy_from_slice(&b[..16]);
        let Some(channel) = self.channels.lock().get(&ch).cloned() else {
            return;
        };
        let msg = &b[16..];
        let handshake = channel.handshake.lock().take();
        if let Some(hs) = handshake {
            self.answer_handshake(&channel, hs, msg).await;
            return;
        }
        let plain = {
            let mut guard = channel.transport.lock().await;
            let Some(t) = guard.as_mut() else { return };
            let mut buf = vec![0u8; msg.len()];
            match t.read_message(msg, &mut buf) {
                Ok(n) => {
                    buf.truncate(n);
                    buf
                }
                Err(_) => {
                    // Replayed or corrupted frame: the channel is dead.
                    drop(guard);
                    self.channels.lock().remove(&ch);
                    let _ = self.out.send(close_msg(&ch)).await;
                    return;
                }
            }
        };
        if plain.len() < 5 {
            return;
        }
        let kind = plain[0];
        let sid = u32::from_be_bytes([plain[1], plain[2], plain[3], plain[4]]);
        let payload = plain[5..].to_vec();
        match kind {
            FRAME_OPEN => self.open_stream(&channel, sid).await,
            FRAME_DATA => {
                let tx = channel.streams.lock().get(&sid).cloned();
                if let Some(tx) = tx {
                    let _ = tx.send(payload).await;
                }
            }
            FRAME_CLOSE => {
                channel.streams.lock().remove(&sid);
            }
            _ => {}
        }
    }

    async fn answer_handshake(
        &self,
        channel: &Arc<Channel>,
        mut hs: snow::HandshakeState,
        msg: &[u8],
    ) {
        let mut payload = vec![0u8; msg.len()];
        if hs.read_message(msg, &mut payload).is_err() {
            self.reject(channel).await;
            return;
        }
        let remote = hs
            .get_remote_static()
            .map(|s| s.to_vec())
            .unwrap_or_default();
        let device = self.st.devices.lock().get(&channel.device_id).cloned();
        let Some(device) =
            device.filter(|d| d.verified && d.status == "approved" && d.noise == remote)
        else {
            warn!("fondation connect: refused a device whose key does not verify");
            self.reject(channel).await;
            return;
        };
        let require = self
            .rt
            .store
            .get_settings()
            .map(|s| s.require_device_approval)
            .unwrap_or(false);
        let allowed = self.st.config().allowed_devices.contains(&device.id);
        let (status, code) = if !require || allowed || self.approval_state(&device) {
            ("ok", String::new())
        } else {
            ("approval_required", device.approval_code.clone())
        };
        let reply = json!({ "status": status, "code": code, "host": machine_name() }).to_string();
        let mut out = vec![0u8; reply.len() + 128];
        let Ok(n) = hs.write_message(reply.as_bytes(), &mut out) else {
            self.reject(channel).await;
            return;
        };
        let mut frame = Vec::with_capacity(16 + n);
        frame.extend_from_slice(&channel.id);
        frame.extend_from_slice(&out[..n]);
        let _ = self.out.send(Message::Binary(frame.into())).await;
        let Ok(t) = hs.into_transport_mode() else {
            self.reject(channel).await;
            return;
        };
        if status == "ok" {
            *channel.transport.lock().await = Some(t);
            self.st
                .connected
                .lock()
                .insert(hex16(&channel.id), (device.id.clone(), now_ms()));
        } else {
            self.channels.lock().remove(&channel.id);
            let _ = self.out.send(close_msg(&channel.id)).await;
        }
    }

    /// Host-level approval: files (or re-reads) a request shown by the Mac toast. Returns
    /// true once a device already connected here approved it.
    fn approval_state(&self, device: &AccountDevice) -> bool {
        let mut approvals = self.st.approvals.lock();
        if let Some(p) = approvals.get(&device.id) {
            match device_approval::relay_request_status(&p.request_id).as_deref() {
                Some("approved") => {
                    approvals.remove(&device.id);
                    drop(approvals);
                    let mut cfg = self.st.config();
                    if !cfg.allowed_devices.contains(&device.id) {
                        cfg.allowed_devices.push(device.id.clone());
                    }
                    self.st.save(cfg);
                    return true;
                }
                Some("pending") => return false,
                _ => {}
            }
        }
        let label = format!("{} (Fondation Connect)", device.name);
        let r = device_approval::file_relay_request(&label, &device.approval_code, now_ms());
        approvals.insert(device.id.clone(), Pending { request_id: r.id });
        false
    }

    async fn reject(&self, channel: &Arc<Channel>) {
        self.channels.lock().remove(&channel.id);
        let _ = self.out.send(close_msg(&channel.id)).await;
    }

    async fn open_stream(&self, channel: &Arc<Channel>, sid: u32) {
        let Some(addr) = *self.st.tunnel_addr.lock() else {
            channel.send_frame(FRAME_CLOSE, sid, &[]).await;
            return;
        };
        let Ok(tcp) = tokio::net::TcpStream::connect(addr).await else {
            channel.send_frame(FRAME_CLOSE, sid, &[]).await;
            return;
        };
        let _ = tcp.set_nodelay(true);
        let (mut rd, mut wr) = tcp.into_split();
        let (tx, mut rx) = mpsc::channel::<Vec<u8>>(64);
        channel.streams.lock().insert(sid, tx);
        tokio::spawn(async move {
            while let Some(chunk) = rx.recv().await {
                if wr.write_all(&chunk).await.is_err() {
                    break;
                }
            }
            let _ = wr.shutdown().await;
        });
        let ch = Arc::clone(channel);
        tokio::spawn(async move {
            let mut buf = vec![0u8; CHUNK];
            loop {
                match rd.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if !ch.send_frame(FRAME_DATA, sid, &buf[..n]).await {
                            break;
                        }
                    }
                }
            }
            ch.streams.lock().remove(&sid);
            ch.send_frame(FRAME_CLOSE, sid, &[]).await;
        });
    }

    /// Sends a control message to every open channel (e.g. revocation notice).
    pub async fn broadcast_control(&self, v: &Value) {
        let chans: Vec<Arc<Channel>> = self.channels.lock().values().cloned().collect();
        for c in chans {
            c.send_frame(FRAME_CONTROL, 0, v.to_string().as_bytes())
                .await;
        }
    }
}

#[cfg(test)]
mod tests;
