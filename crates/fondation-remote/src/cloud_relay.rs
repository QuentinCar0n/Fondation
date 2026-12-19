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
use std::time::{Duration, Instant};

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
use crate::cloud_mux::{FRAME_CLOSE, FRAME_DATA, FRAME_OPEN, Link, MUX_VERSION, MuxSession};
use crate::{FondationRuntime, device_approval, now_ms};

pub const NOISE_PARAMS: &str = "Noise_IK_25519_ChaChaPoly_SHA256";
const CHUNK: usize = 16 * 1024;
/// Relay socket: connect and login deadlines, keepalive and dead-socket detection. The relay
/// pings every 30 s, so 50 s without any inbound message means the socket is gone (a Mac that
/// slept, a network change, a NAT that forgot the flow).
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const LOGIN_TIMEOUT: Duration = Duration::from_secs(10);
const PING_EVERY: Duration = Duration::from_secs(15);
const READ_IDLE: Duration = Duration::from_secs(50);
/// A session online this long resets the reconnect backoff.
const STABLE_SESSION: Duration = Duration::from_secs(30);
/// Retrying the relay costs one failed DNS lookup or TCP connect; while it is down, every
/// device that is not on the Mac's LAN sees the Mac offline. A short cap brings the Mac back
/// within a few seconds of the network (a 15 s cap kept it offline up to 15 s longer than
/// the network outage itself).
const MAX_BACKOFF_MS: u64 = 5_000;
/// Last verified device list (`<data-dir>/cloud_devices.json`, mode 0600), restored at start.
const DEVICE_CACHE_FILE: &str = "cloud_devices.json";
/// A copy older than this is not trusted: the account service must answer first.
const DEVICE_CACHE_MAX_AGE: Duration = Duration::from_secs(7 * 24 * 3600);
/// An unchanged copy is written again after this long, so its age tracks the last answer.
const DEVICE_CACHE_REWRITE_AFTER: Duration = Duration::from_secs(3600);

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
    /// "Allow LAN connections" (T3 `serverExposureMode: network-accessible`): approved
    /// devices on the same network or tailnet reach this daemon directly, through the same
    /// Noise channel as the relay. On by default, like T3.
    #[serde(default = "yes")]
    pub direct: bool,
}

fn unlinked() -> String {
    "unlinked".into()
}

fn yes() -> bool {
    true
}

#[derive(Debug, Clone, Serialize)]
pub struct AccountDevice {
    pub id: String,
    pub name: String,
    pub platform: String,
    #[serde(skip)]
    pub noise: Vec<u8>,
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
    /// When `devices` was last pulled (or the copy restored at start was saved).
    devices_pulled_ms: Mutex<Option<i64>>,
    connected: Mutex<HashMap<String, (String, i64)>>,
    approvals: Mutex<HashMap<String, Pending>>,
    noise_private: Vec<u8>,
    pub noise_public: Vec<u8>,
    tunnel_addr: Mutex<Option<SocketAddr>>,
    /// Device id of each open tunnel stream, by the local port of its loopback connection, so
    /// the tunnel listener knows which paired device sent a request (`TunnelDevice`).
    tunnel_peers: Mutex<HashMap<u16, String>>,
    wake: Notify,
    http: reqwest::Client,
    /// Resumable mux sessions (relay and LAN direct), by session id.
    pub(crate) sessions: Mutex<HashMap<[u8; 16], Arc<MuxSession>>>,
    pub(crate) link_stats: Mutex<LinkStats>,
}

/// Relay link diagnostics shown in `/api/cloud/status`.
#[derive(Debug, Default, Clone, Serialize)]
pub struct LinkStats {
    pub sessions_opened: u64,
    pub online_since_ms: Option<i64>,
    pub last_drop_ms: Option<i64>,
    pub last_drop_reason: Option<String>,
    pub last_reconnect_ms: Option<u64>,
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
                direct: true,
                ..Default::default()
            });
        Arc::new(Self {
            data_dir: data_dir.to_path_buf(),
            cfg: Mutex::new(cfg),
            relay: Mutex::new("disabled".into()),
            last_error: Mutex::new(None),
            devices: Mutex::new(HashMap::new()),
            devices_pulled_ms: Mutex::new(None),
            connected: Mutex::new(HashMap::new()),
            approvals: Mutex::new(HashMap::new()),
            noise_private: private,
            noise_public: public,
            tunnel_addr: Mutex::new(None),
            tunnel_peers: Mutex::new(HashMap::new()),
            wake: Notify::new(),
            http: reqwest::Client::builder()
                .connect_timeout(Duration::from_secs(8))
                .timeout(Duration::from_secs(15))
                .build()
                .expect("http client"),
            sessions: Mutex::new(HashMap::new()),
            link_stats: Mutex::new(LinkStats::default()),
        })
    }

    pub fn config(&self) -> CloudConfig {
        self.cfg.lock().clone()
    }

    pub(crate) fn save(&self, cfg: CloudConfig) {
        if let Ok(bytes) = serde_json::to_vec_pretty(&cfg)
            && let Err(e) = write_private(&self.data_dir.join("cloud.json"), &bytes)
        {
            warn!("cloud.json not saved: {e}");
        }
        *self.cfg.lock() = cfg;
        self.wake.notify_waiters();
    }

    pub(crate) fn set_relay(&self, s: &str) {
        *self.relay.lock() = s.into();
    }

    fn set_error(&self, e: Option<String>) {
        *self.last_error.lock() = e;
    }

    /// Relay link state: disabled | connecting | online | offline.
    pub(crate) fn relay_state(&self) -> String {
        self.relay.lock().clone()
    }

    /// Time since the device list (with its revocations) was last pulled; `None`: never.
    pub(crate) fn device_list_age_ms(&self, now_ms: i64) -> Option<i64> {
        self.devices_pulled_ms.lock().map(|t| now_ms - t)
    }

    /// Loopback listener that serves the daemon router to remote devices.
    /// The paired device behind the tunnel connection from local port `port`.
    pub(crate) fn tunnel_device(&self, port: u16) -> Option<crate::local_guard::TunnelDevice> {
        let id = self.tunnel_peers.lock().get(&port).cloned()?;
        let (name, platform) = self
            .devices
            .lock()
            .get(&id)
            .map(|d| (d.name.clone(), d.platform.clone()))
            .unwrap_or_default();
        Some(crate::local_guard::TunnelDevice { id, name, platform })
    }

    pub(crate) fn tunnel_addr(&self) -> Option<SocketAddr> {
        *self.tunnel_addr.lock()
    }

    pub(crate) fn noise_private(&self) -> &[u8] {
        &self.noise_private
    }

    pub(crate) fn http(&self) -> &reqwest::Client {
        &self.http
    }

    /// Forgets the link on this machine and ends every remote session (`connect unlink`).
    pub(crate) fn forget_local(&self) {
        self.save(CloudConfig {
            status: unlinked(),
            direct: self.config().direct,
            ..Default::default()
        });
        self.devices.lock().clear();
        self.remove_device_cache();
        self.connected.lock().clear();
        self.close_sessions_except(&|_| false);
        self.set_relay("disabled");
    }

    fn device_cache_path(&self) -> PathBuf {
        self.data_dir.join(DEVICE_CACHE_FILE)
    }

    /// Keeps the parts of a `/v1/hosts/me` answer that the device check needs (public keys,
    /// certificates, statuses, names), with the time it was saved. No credential is in it.
    pub(crate) fn save_device_cache(&self, v: &Value) {
        let devices: Vec<Value> = v["devices"]
            .as_array()
            .map(|list| {
                list.iter()
                    .map(|d| {
                        json!({
                            "id": d["id"], "name": d["name"], "platform": d["platform"],
                            "status": d["status"], "noise_pub": d["noise_pub"],
                            "sign_pub": d["sign_pub"], "cert_sig": d["cert_sig"],
                            "issuer": d["issuer"],
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        let mut copy = json!({
            "status": v["status"],
            "root_device_id": v["root_device_id"],
            "issuer": v["issuer"],
            "cert_sig": v["cert_sig"],
            "devices": devices,
        });
        // The account is read every minute: the file is written again only when it changed or
        // is getting old, not on every read.
        if let Some(mut old) = self.load_device_cache() {
            let age_ms = now_ms().saturating_sub(old["saved_ms"].as_i64().unwrap_or(0));
            if let Some(o) = old.as_object_mut() {
                o.remove("saved_ms");
            }
            if old == copy && age_ms < DEVICE_CACHE_REWRITE_AFTER.as_millis() as i64 {
                return;
            }
        }
        copy["saved_ms"] = json!(now_ms());
        if let Ok(bytes) = serde_json::to_vec(&copy)
            && let Err(e) = write_private(&self.device_cache_path(), &bytes)
        {
            warn!(error = %e, "cloud_devices_cache_not_saved");
        }
    }

    /// The saved answer, if it is an approved one and younger than `DEVICE_CACHE_MAX_AGE`.
    pub(crate) fn load_device_cache(&self) -> Option<Value> {
        let v: Value =
            serde_json::from_slice(&std::fs::read(self.device_cache_path()).ok()?).ok()?;
        let age_ms = now_ms().saturating_sub(v["saved_ms"].as_i64()?);
        if v["status"].as_str() != Some("approved")
            || !(0..=DEVICE_CACHE_MAX_AGE.as_millis() as i64).contains(&age_ms)
        {
            return None;
        }
        Some(v)
    }

    pub(crate) fn remove_device_cache(&self) {
        let _ = std::fs::remove_file(self.device_cache_path());
    }

    pub(crate) fn devices_snapshot(&self) -> HashMap<String, AccountDevice> {
        self.devices.lock().clone()
    }

    /// Resumable session `id` of `device`, if it is still alive.
    pub(crate) fn find_session(&self, id: &[u8], device: &str) -> Option<Arc<MuxSession>> {
        let mut sessions = self.sessions.lock();
        sessions.retain(|_, s| !s.is_closed());
        let key: [u8; 16] = id.try_into().ok()?;
        sessions
            .get(&key)
            .filter(|s| s.device_id == device)
            .cloned()
    }

    /// Registers a fresh session. Older detached sessions of the same device can never be
    /// resumed any more (the device only remembers its latest one): they end now.
    pub(crate) fn add_session(&self, s: &Arc<MuxSession>) {
        let mut sessions = self.sessions.lock();
        sessions.retain(|_, o| {
            let stale = o.device_id == s.device_id && !o.is_attached();
            if stale {
                o.close();
            }
            !stale && !o.is_closed()
        });
        sessions.insert(s.id, Arc::clone(s));
    }

    /// Ends every session of a device that is no longer allowed.
    pub(crate) fn close_sessions_except(&self, allowed: &dyn Fn(&str) -> bool) {
        self.sessions.lock().retain(|_, s| {
            let keep = allowed(&s.device_id) && !s.is_closed();
            if !keep {
                s.close();
            }
            keep
        });
    }
}

static STATE: OnceLock<Arc<CloudState>> = OnceLock::new();

/// The daemon's Fondation Connect state, created on first use.
pub fn state(rt: &FondationRuntime) -> Arc<CloudState> {
    Arc::clone(STATE.get_or_init(|| CloudState::load(rt.store.data_dir())))
}

pub(crate) fn host_sign_pub(rt: &FondationRuntime) -> Vec<u8> {
    certs::unb64(&rt.identity.public_key_b64()).unwrap_or_default()
}

pub(crate) fn host_id_of(rt: &FondationRuntime) -> String {
    certs::host_id(&host_sign_pub(rt))
}

pub(crate) fn sign(rt: &FondationRuntime, msg: &[u8]) -> String {
    rt.identity.sign(msg)
}

pub(crate) fn machine_name() -> String {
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
    let connect_cli = crate::cloud_webhooks::cli_router(Arc::clone(&rt));
    Router::new()
        .route("/api/cloud/status", get(api_status))
        .route("/api/cloud/identity", get(api_identity))
        .route("/api/cloud/link", post(api_link))
        .route("/api/cloud/request", post(api_request))
        .route("/api/cloud/enabled", post(api_enabled))
        .route("/api/cloud/forget", post(api_forget))
        .route("/api/cloud/direct", post(api_direct))
        .with_state(Ctx { rt, st })
        .merge(connect_cli)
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
        "direct_enabled": cfg.direct,
        "link": c.st.link_stats.lock().clone(),
        "sessions": c.st.sessions.lock().values().filter(|s| !s.is_closed()).map(|s| json!({
            "device_id": s.device_id,
            "resumable": s.resumable,
            "attached": s.is_attached(),
            "unacked_bytes": s.unacked_bytes(),
            "stats": s.stats(),
        })).collect::<Vec<_>>(),
        "direct": crate::cloud_direct::status(),
        "webhooks": crate::cloud_webhooks::status_json(&c.rt, &c.st),
        "account": crate::cloud_webhooks::account_info(),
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
    link_guard::check_link_caller()?;
    link_guard::check_account_url(&b.account_url)?;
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
    link_guard::check_account_url(&b.account_url)?;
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

/// "Allow LAN connections". Turning it off closes the direct links at once.
async fn api_direct(State(c): State<Ctx>, Json(b): Json<EnabledBody>) -> Json<Value> {
    let mut cfg = c.st.config();
    cfg.direct = b.enabled;
    c.st.save(cfg);
    Json(json!({ "direct_enabled": b.enabled }))
}

/// Forgets the link on this machine only (the account keeps the host until Deregister).
async fn api_forget(State(c): State<Ctx>) -> Json<Value> {
    c.st.save(CloudConfig {
        status: unlinked(),
        direct: c.st.config().direct,
        ..Default::default()
    });
    c.st.devices.lock().clear();
    c.st.remove_device_cache();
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
        // Another path already changed the link meanwhile (`connect unlink`): keep its state.
        if cfg.host_token.as_deref() != Some(token.as_str()) {
            return Err(format!("Machine status: {status}"));
        }
        if status == "revoked" || status == "rejected" {
            cfg.status = status.clone();
            cfg.enabled = false;
            cfg.host_token = None;
            st.save(cfg);
            // Removed from the account: every remote session ends now, relay and LAN alike.
            st.devices.lock().clear();
            st.remove_device_cache();
            st.close_sessions_except(&|_| false);
        }
        return Err(format!("Machine status: {status}"));
    }
    let mut cfg = st.config();
    let verified = verified_devices(rt, st, &cfg, &v)?;
    *st.devices.lock() = verified.devices;
    *st.devices_pulled_ms.lock() = Some(now_ms());
    // A daemon that restarts while the account service is out of reach (network still coming
    // up, VPN reconnecting, service redeploying) still knows which devices it trusts: without
    // this copy it refused every device, on the relay and on the LAN alike, until the service
    // answered again.
    st.save_device_cache(&v);
    let root = verified.root_sign;
    let root_id = verified.root_id;
    if cfg.root_sign_pub.is_none() {
        cfg.root_sign_pub = Some(certs::b64(&root));
        cfg.root_device_id = Some(root_id);
    }
    cfg.account_id = v["account_id"].as_str().map(str::to_string);
    crate::cloud_webhooks::after_refresh(st, &cfg);
    if cfg.status != "linked" {
        cfg.status = "linked".into();
        cfg.linked_ms = Some(now_ms());
    }
    st.save(cfg);
    Ok(())
}

/// Devices of a `/v1/hosts/me` answer whose certificates chain to the account root this
/// machine trusts, and that root.
struct VerifiedDevices {
    devices: HashMap<String, AccountDevice>,
    root_id: String,
    root_sign: Vec<u8>,
}

/// Verifies a `/v1/hosts/me` answer: the root against the pinned one (or the expected
/// fingerprint), this machine's certificate, and every device's chain. Shared by the live
/// refresh and the copy restored at start, so a copy on disk is trusted exactly as much as
/// the answer it came from.
fn verified_devices(
    rt: &FondationRuntime,
    st: &CloudState,
    cfg: &CloudConfig,
    v: &Value,
) -> Result<VerifiedDevices, String> {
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
                approval_code,
                status,
                verified,
            },
        );
    }
    let root_sign = root.sign.clone();
    Ok(VerifiedDevices {
        devices,
        root_id,
        root_sign,
    })
}

/// Puts back the devices of the last account answer saved on disk, verified again against
/// the pinned root. Only for a linked machine whose root is pinned (no trust on first use
/// from a file), and only while the copy is recent. Returns how many devices it restored.
pub(crate) fn restore_cached_devices(rt: &FondationRuntime, st: &CloudState) -> usize {
    let cfg = st.config();
    if cfg.status != "linked" || cfg.host_token.is_none() || cfg.root_sign_pub.is_none() {
        return 0;
    }
    if !st.devices.lock().is_empty() {
        return 0;
    }
    let Some(v) = st.load_device_cache() else {
        return 0;
    };
    match verified_devices(rt, st, &cfg, &v) {
        Ok(verified) => {
            let n = verified.devices.len();
            let mut devices = st.devices.lock();
            // A live refresh that landed meanwhile wins.
            if devices.is_empty() {
                *devices = verified.devices;
                *st.devices_pulled_ms.lock() = v["saved_ms"].as_i64();
            }
            n
        }
        Err(e) => {
            warn!(error = %e, "cloud_devices_cache_rejected");
            st.remove_device_cache();
            0
        }
    }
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
                // Remote devices only: large JSON (shell, timeline pages) is gzipped when the
                // client asks for it. The default predicate never compresses SSE, images or
                // tiny bodies, and WebSocket upgrades have no body, so streams stay live.
                let app = crate::build_router(rt2)
                    .layer(tower_http::compression::CompressionLayer::new().gzip(true))
                    .layer(axum::middleware::from_fn(block_cloud_routes))
                    // Managed policy: tunnel requests are remote (clients, connect, previewTunnel).
                    .layer(axum::middleware::from_fn(
                        crate::managed_policy::mark_remote,
                    ))
                    // Noise_IK and device certificates already authenticate the peer: the
                    // local guard skips the API token (Host and Origin rules still apply).
                    .layer(axum::middleware::from_fn_with_state(
                        Arc::clone(&st2),
                        mark_tunnel_peer,
                    ));
                let _ = axum::serve(
                    listener,
                    app.into_make_service_with_connect_info::<SocketAddr>(),
                )
                .await;
            }
            Err(e) => warn!("cloud tunnel listener: {e}"),
        }
    });
    crate::cloud_direct::spawn(Arc::clone(&rt), Arc::clone(&st));
    tokio::spawn(async move {
        // A panic inside the relay session (a malformed relay frame, say) used to end this task
        // for good: the Mac stayed unreachable from the phone until the daemon restarted.
        loop {
            let task = tokio::spawn(supervise(Arc::clone(&rt), Arc::clone(&st)));
            match task.await {
                Err(e) if e.is_panic() => {
                    warn!(error = %e, "cloud_relay_supervisor_panicked_restarting");
                    st.set_relay("connecting");
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
                _ => break,
            }
        }
    });
}

/// Marks a request of the tunnel listener as a tunnel request (`TunnelPeer`, no API token
/// needed) only when it really is one: its connection is a tunnel stream this daemon opened
/// (`tunnel_peers`, which also gives the paired device as `TunnelDevice`), or it carries this
/// process's tunnel secret (held webhooks, `cloud_webhooks::deliver`). Any other local process
/// that connects to this loopback port is an ordinary local client for the guard.
async fn mark_tunnel_peer(
    State(st): State<Arc<CloudState>>,
    mut req: axum::extract::Request,
    next: axum::middleware::Next,
) -> axum::response::Response {
    let own = crate::local_guard::take_tunnel_secret(&mut req);
    let port = req
        .extensions()
        .get::<axum::extract::ConnectInfo<SocketAddr>>()
        .map(|c| c.0.port());
    if let Some(device) = port.and_then(|p| st.tunnel_device(p)) {
        req.extensions_mut().insert(crate::local_guard::TunnelPeer);
        req.extensions_mut().insert(device);
    } else if own {
        req.extensions_mut().insert(crate::local_guard::TunnelPeer);
    } else {
        tracing::debug!("tunnel_listener_unknown_peer");
    }
    next.run(req).await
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

/// Next reconnect delay: immediate-ish after a session that was stable, exponential (with
/// jitter) while the relay keeps failing, capped at `MAX_BACKOFF_MS`.
fn next_backoff_ms(prev_ms: u64, online_for: Option<Duration>) -> u64 {
    match online_for {
        Some(d) if d >= STABLE_SESSION => 250,
        _ => (prev_ms.max(250) * 2).min(MAX_BACKOFF_MS),
    }
}

async fn supervise(rt: Arc<FondationRuntime>, st: Arc<CloudState>) {
    let mut backoff_ms = 250u64;
    let restored = restore_cached_devices(&rt, &st);
    if restored > 0 {
        info!(devices = restored, "cloud_devices_restored");
    }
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
        // The device list is needed for handshakes. Once known, refreshing it must not delay
        // the reconnect (an offline network makes this request wait for its timeout).
        if st.devices.lock().is_empty() {
            if let Err(e) = refresh(&rt, &st).await {
                st.set_error(Some(e));
            }
        } else {
            let (rt3, st3) = (Arc::clone(&rt), Arc::clone(&st));
            tokio::spawn(async move {
                let _ = refresh(&rt3, &st3).await;
            });
        }
        st.set_relay("connecting");
        let started = Instant::now();
        let mut online_at: Option<Instant> = None;
        let result = run_session(&rt, &st, &mut online_at).await;
        let reason = match &result {
            Ok(()) => "closed".to_string(),
            Err(e) => {
                st.set_error(Some(e.clone()));
                warn!("fondation connect relay: {e}");
                if e.starts_with("Relay refused this machine") {
                    // Removed or rejected meanwhile: read the account now (it flips the link
                    // to revoked and ends every remote session) instead of retrying blindly.
                    let _ = refresh(&rt, &st).await;
                }
                e.clone()
            }
        };
        st.set_relay("offline");
        st.connected.lock().clear();
        let online_for = online_at.map(|t| t.elapsed());
        backoff_ms = next_backoff_ms(backoff_ms, online_for);
        {
            let mut ls = st.link_stats.lock();
            ls.online_since_ms = None;
            ls.last_drop_ms = Some(now_ms());
            ls.last_drop_reason = Some(reason);
        }
        info!(
            duration_ms = started.elapsed().as_millis() as u64,
            retry_in_ms = backoff_ms,
            "relay_session_ended"
        );
        let jitter = rand::random::<u64>() % (backoff_ms / 4 + 1);
        let _ = tokio::time::timeout(
            Duration::from_millis(backoff_ms + jitter),
            st.wake.notified(),
        )
        .await;
    }
}

/// One relay connection: login, then route frames until it drops. `online_at` is set once
/// the relay accepted the login.
async fn run_session(
    rt: &Arc<FondationRuntime>,
    st: &Arc<CloudState>,
    online_at: &mut Option<Instant>,
) -> Result<(), String> {
    let cfg = st.config();
    let token = cfg.host_token.clone().ok_or("Not linked.")?;
    let ws_url = format!(
        "{}/v1/relay/host",
        cfg.account_url.replacen("http", "ws", 1)
    );
    let t0 = Instant::now();
    let (ws, _) = tokio::time::timeout(CONNECT_TIMEOUT, tokio_tungstenite::connect_async(&ws_url))
        .await
        .map_err(|_| "Relay offline: connect timed out.".to_string())?
        .map_err(|e| format!("Relay offline: {e}"))?;
    let (mut sink, mut stream) = ws.split();
    let login = async {
        let challenge = match stream.next().await {
            Some(Ok(Message::Text(t))) => {
                serde_json::from_str::<Value>(&t).map_err(|e| e.to_string())?
            }
            _ => return Err("Relay closed during login.".to_string()),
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
            Some(Ok(Message::Text(t))) if t.contains("\"ready\"") => Ok(()),
            Some(Ok(Message::Text(t))) => Err(format!("Relay refused this machine: {t}")),
            _ => Err("Relay closed during login.".to_string()),
        }
    };
    tokio::time::timeout(LOGIN_TIMEOUT, login)
        .await
        .map_err(|_| "Relay login timed out.".to_string())??;
    st.set_relay("online");
    st.set_error(None);
    *online_at = Some(Instant::now());
    {
        let mut ls = st.link_stats.lock();
        ls.sessions_opened += 1;
        ls.online_since_ms = Some(now_ms());
        ls.last_reconnect_ms = Some(t0.elapsed().as_millis() as u64);
    }
    info!(
        connect_ms = t0.elapsed().as_millis() as u64,
        "fondation connect relay online"
    );

    // Unbounded: every reliable frame is also counted in its session's unacked budget, which
    // makes stream readers wait, so this queue stays bounded by the sessions' window.
    let (tx, mut rx) = mpsc::unbounded_channel::<Message>();
    let writer = tokio::spawn(async move {
        while let Some(m) = rx.recv().await {
            if sink.send(m).await.is_err() {
                break;
            }
        }
    });
    let router = Arc::new(FrameRouter::new(Arc::clone(rt), Arc::clone(st), tx.clone()));
    let mut poll = tokio::time::interval(Duration::from_secs(60));
    poll.tick().await;
    let mut ping = tokio::time::interval(PING_EVERY);
    ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    ping.tick().await;
    let mut last_rx = Instant::now();
    let mut last_tick = Instant::now();
    let result = loop {
        tokio::select! {
            msg = stream.next() => {
                last_rx = Instant::now();
                match msg {
                    Some(Ok(Message::Binary(b))) => router.on_binary(&b).await,
                    Some(Ok(Message::Text(t))) => router.on_text(&t).await,
                    Some(Ok(Message::Ping(_))) | Some(Ok(Message::Pong(_))) => {}
                    Some(Ok(Message::Close(_))) | None => break Ok(()),
                    Some(Ok(_)) => {}
                    Some(Err(e)) => break Err(e.to_string()),
                }
            }
            _ = ping.tick() => {
                // A tick far later than scheduled means the Mac slept: the socket is almost
                // certainly dead, reconnect now instead of waiting for the idle timeout.
                let gap = last_tick.elapsed();
                last_tick = Instant::now();
                if gap > PING_EVERY * 2 + Duration::from_secs(5) {
                    break Err(format!("Woke up after {} s: reconnecting.", gap.as_secs()));
                }
                if last_rx.elapsed() > READ_IDLE {
                    break Err("Relay socket went silent.".into());
                }
                if tx.send(Message::Ping(Vec::new().into())).is_err() || writer.is_finished() {
                    break Err("Relay socket closed.".into());
                }
            }
            _ = poll.tick() => {
                let (rt3, st3, r3) = (Arc::clone(rt), Arc::clone(st), Arc::clone(&router));
                tokio::spawn(async move {
                    let _ = refresh(&rt3, &st3).await;
                    r3.drop_unknown();
                });
                if !st.config().enabled { break Ok(()); }
            }
        }
    };
    router.detach_all();
    writer.abort();
    result
}

/// One relay channel (one device socket on the relay) and the session it carries.
struct Channel {
    id: [u8; 16],
    device_id: String,
    handshake: Mutex<Option<snow::HandshakeState>>,
    session: Mutex<Option<(Arc<MuxSession>, u64)>>,
}

impl Channel {
    fn detach(&self) {
        if let Some((s, epoch)) = self.session.lock().take() {
            s.detach(epoch);
        }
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

pub(crate) type Out = crate::cloud_mux::Out;

/// Routes relay frames to Noise channels. Public for the in-process tests. The LAN direct
/// path reuses it with one synthetic channel per TCP connection.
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
                self.open_channel(ch, dev);
            }
            Some("close") => {
                if let Some(ch) = v["channel"].as_str().and_then(parse_ch) {
                    if let Some(c) = self.channels.lock().remove(&ch) {
                        c.detach();
                    }
                    self.st.connected.lock().remove(&hex16(&ch));
                }
            }
            // A guest link call forwarded by the relay (guest_share.rs answers it).
            Some("guest_req") => {
                crate::guest_share::on_relay_request(Arc::clone(&self.rt), self.out.clone(), v);
            }
            Some("webhook") => {
                crate::cloud_webhooks::on_webhook(&self.rt, &self.st, &v, self.out.clone());
            }
            Some("host_removed") => {
                // Removed from the account (Remove on a device, or `connect unlink`).
                let _ = refresh(&self.rt, &self.st).await;
            }
            Some("revoked") | Some("devices_changed") => {
                let _ = refresh(&self.rt, &self.st).await;
                self.drop_unknown();
            }
            _ => {}
        }
    }

    /// A device opened channel `ch`: its Noise handshake comes next.
    pub(crate) fn open_channel(&self, ch: [u8; 16], dev: &str) {
        let prologue = format!("fondation-relay/1\n{}\n{dev}", host_id_of(&self.rt));
        let hs = snow::Builder::new(NOISE_PARAMS.parse().expect("noise params"))
            .local_private_key(&self.st.noise_private)
            .and_then(|b| b.prologue(prologue.as_bytes()))
            .and_then(|b| b.build_responder());
        let Ok(hs) = hs else { return };
        let channel = Arc::new(Channel {
            id: ch,
            device_id: dev.to_string(),
            handshake: Mutex::new(Some(hs)),
            session: Mutex::new(None),
        });
        if let Some(old) = self.channels.lock().insert(ch, channel) {
            old.detach();
        }
    }

    /// True once channel `ch` finished its Noise handshake and carries a session (the LAN
    /// direct path counts a connection as established only from then on).
    pub(crate) fn is_established(&self, ch: &[u8; 16]) -> bool {
        self.channels
            .lock()
            .get(ch)
            .is_some_and(|c| c.session.lock().is_some())
    }

    /// The relay socket is gone: every channel detaches, resumable sessions wait.
    pub fn detach_all(&self) {
        let chans: Vec<Arc<Channel>> = self.channels.lock().drain().map(|(_, c)| c).collect();
        for c in chans {
            c.detach();
            self.st.connected.lock().remove(&hex16(&c.id));
        }
    }

    fn device_ok(&self, devices: &HashMap<String, AccountDevice>, id: &str) -> bool {
        devices
            .get(id)
            .map(|d| d.verified && d.status == "approved")
            .unwrap_or(false)
    }

    /// Closes channels and sessions of devices that are no longer approved on the account.
    pub fn drop_unknown(&self) {
        let devices = self.st.devices.lock().clone();
        let mut gone = vec![];
        self.channels.lock().retain(|ch, c| {
            let ok = self.device_ok(&devices, &c.device_id);
            if !ok {
                gone.push((*ch, Arc::clone(c)));
            }
            ok
        });
        for (ch, c) in gone {
            c.detach();
            self.st.connected.lock().remove(&hex16(&ch));
            let _ = self.out.send(close_msg(&ch));
        }
        self.st
            .close_sessions_except(&|d| self.device_ok(&devices, d));
    }

    fn kill_channel(&self, ch: &[u8; 16]) {
        if let Some(c) = self.channels.lock().remove(ch) {
            c.detach();
        }
        self.st.connected.lock().remove(&hex16(ch));
        let _ = self.out.send(close_msg(ch));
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
        let Some((session, epoch)) = channel.session.lock().clone() else {
            return;
        };
        let (kind, sid, payload) = match session.on_cipher(epoch, msg) {
            Ok(Some(f)) => f,
            Ok(None) => return,
            Err(()) => {
                // Replayed or corrupted frame: this link is dead (a resumable session waits).
                self.kill_channel(&ch);
                return;
            }
        };
        match kind {
            FRAME_OPEN => self.open_stream(&session, sid).await,
            FRAME_DATA => {
                let tx = session.streams.lock().get(&sid).cloned();
                if let Some(tx) = tx {
                    let _ = tx.send(payload);
                }
            }
            FRAME_CLOSE => {
                session.streams.lock().remove(&sid);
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
        let Ok(plen) = hs.read_message(msg, &mut payload) else {
            self.reject(channel).await;
            return;
        };
        let hello: Value = serde_json::from_slice(&payload[..plen]).unwrap_or(Value::Null);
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
            .map(|s| s.device_approval)
            .unwrap_or_default()
            // A relayed device is never on the local network.
            .required(false);
        // A device approved on the account (checked above) needs no second approval here: it
        // proves presence with Face ID per sensitive session instead (presence.rs).
        let account_approved = device.verified && device.status == "approved";
        let allowed = account_approved || self.st.config().allowed_devices.contains(&device.id);
        let (status, code) = if !require || allowed || self.approval_state(&device) {
            ("ok", String::new())
        } else {
            ("approval_required", device.approval_code.clone())
        };
        // Mux v2: resume the device's session when it still exists here.
        let resumable = status == "ok" && hello["mux"].as_u64().unwrap_or(1) >= 2;
        let (session, resumed) = if status != "ok" {
            (None, false)
        } else if resumable {
            match hello["resume"]
                .as_str()
                .and_then(unhex)
                .and_then(|id| self.st.find_session(&id, &device.id))
            {
                Some(s) => (Some(s), true),
                None => (Some(MuxSession::new(&device.id, true)), false),
            }
        } else {
            (Some(MuxSession::new(&device.id, false)), false)
        };
        let mut reply = json!({ "status": status, "code": code, "host": machine_name() });
        if let Some(s) = session.as_ref().filter(|s| s.resumable) {
            reply["mux"] = json!(MUX_VERSION);
            reply["session"] = json!(hex16(&s.id));
            reply["resumed"] = json!(resumed);
            reply["rx"] = json!(if resumed { s.rx_count() } else { 0 });
            if let Some(addrs) = crate::cloud_direct::advertised(&self.st) {
                reply["direct"] = addrs;
            }
        }
        let reply = reply.to_string();
        let mut out = vec![0u8; reply.len() + 128];
        let Ok(n) = hs.write_message(reply.as_bytes(), &mut out) else {
            self.reject(channel).await;
            return;
        };
        let mut frame = Vec::with_capacity(16 + n);
        frame.extend_from_slice(&channel.id);
        frame.extend_from_slice(&out[..n]);
        let _ = self.out.send(Message::Binary(frame.into()));
        let Ok(t) = hs.into_transport_mode() else {
            self.reject(channel).await;
            return;
        };
        let Some(session) = session else {
            self.channels.lock().remove(&channel.id);
            let _ = self.out.send(close_msg(&channel.id));
            return;
        };
        let peer_rx = if resumed {
            hello["rx"].as_u64().unwrap_or(0)
        } else {
            0
        };
        let epoch = session.attach(
            Link {
                prefix: channel.id.to_vec(),
                transport: t,
                out: self.out.clone(),
            },
            peer_rx,
        );
        if session.resumable && !resumed {
            self.st.add_session(&session);
        }
        if resumed {
            info!(
                retransmitted = session.stats().retransmitted_frames,
                "relay_session_resumed"
            );
        }
        *channel.session.lock() = Some((session, epoch));
        self.st
            .connected
            .lock()
            .insert(hex16(&channel.id), (device.id.clone(), now_ms()));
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
        let _ = self.out.send(close_msg(&channel.id));
    }

    async fn open_stream(&self, session: &Arc<MuxSession>, sid: u32) {
        let addr = *self.st.tunnel_addr.lock();
        let tcp = match addr {
            Some(addr) => tokio::net::TcpStream::connect(addr).await.ok(),
            None => None,
        };
        let Some(tcp) = tcp else {
            session.send_now(FRAME_CLOSE, sid, &[]);
            return;
        };
        let _ = tcp.set_nodelay(true);
        // Registered before any byte goes out: the listener sees the request after this.
        let port = tcp.local_addr().ok().map(|a| a.port());
        if let Some(port) = port {
            self.st
                .tunnel_peers
                .lock()
                .insert(port, session.device_id.clone());
        }
        let (mut rd, mut wr) = tcp.into_split();
        let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
        session.streams.lock().insert(sid, tx);
        tokio::spawn(async move {
            while let Some(chunk) = rx.recv().await {
                if wr.write_all(&chunk).await.is_err() {
                    break;
                }
            }
            let _ = wr.shutdown().await;
        });
        let s = Arc::clone(session);
        let st = Arc::clone(&self.st);
        tokio::spawn(async move {
            let mut buf = vec![0u8; CHUNK];
            loop {
                match rd.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if !s.send(FRAME_DATA, sid, &buf[..n]).await {
                            break;
                        }
                    }
                }
            }
            s.streams.lock().remove(&sid);
            if let Some(port) = port {
                st.tunnel_peers.lock().remove(&port);
            }
            s.send_now(FRAME_CLOSE, sid, &[]);
        });
    }
}

mod hex;
pub(crate) mod link_guard;
use hex::{parse_ch, unhex};

#[cfg(test)]
mod tests;

#[cfg(test)]
mod resume_tests;

#[cfg(test)]
mod device_cache_tests;
