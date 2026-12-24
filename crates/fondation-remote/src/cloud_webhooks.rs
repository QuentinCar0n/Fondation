//! Fondation Connect, daemon side of the second lot: webhook requests are kept for up to 24 hours
//! while this environment is offline (`fondationd connect link|unlink`).
//!
//! Held webhooks: the account service exposes `POST <relay>/v1/hooks/<host_id>/<token>`,
//! seals each request to this machine's Noise key (`Noise_N_25519_AESGCM_SHA256`, then
//! transport chunks) and sends it on the relay socket as `{"type":"webhook","id":N,...}`,
//! in id order, again after every reconnect until acknowledged. Here one worker opens each
//! request, posts it unchanged to the local `/api/hooks/<token>` (so the task's own HMAC
//! check, filters, replay key and delivery log all apply), then answers
//! `{"type":"webhook_ack","id":N,"status":...}`. Ids already run are kept 25 h on disk, so
//! a request replayed after a lost acknowledgement never runs twice.
//!
//! CLI routes (API token only, never through the tunnel): `POST /api/cloud/link-code` and
//! `POST /api/cloud/unlink`, used by `fondationd connect link|unlink`.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use base64::Engine;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tracing::{info, warn};

use crate::cloud_certs as certs;
use crate::cloud_relay::{CloudConfig, CloudState, host_id_of, machine_name, sign};
use crate::{FondationRuntime, now_ms};

pub const SEALED_PARAMS: &str = "Noise_N_25519_AESGCM_SHA256";
/// Ids already run are remembered this long (the relay keeps a request 24 h).
const SEEN_FOR_MS: i64 = 25 * 3600 * 1000;

pub fn prologue(host_id: &str) -> String {
    format!("fondation-webhook/1\n{host_id}")
}

/// Opens a request sealed by the account service (`services/account/internal/sealed`).
pub fn open(private: &[u8], host_id: &str, sealed: &[u8]) -> Result<Vec<u8>, String> {
    if sealed.len() < 48 {
        return Err("sealed request too short".into());
    }
    let pro = prologue(host_id);
    let mut hs = snow::Builder::new(SEALED_PARAMS.parse().map_err(|_| "noise params")?)
        .local_private_key(private)
        .and_then(|b| b.prologue(pro.as_bytes()))
        .and_then(|b| b.build_responder())
        .map_err(|e| e.to_string())?;
    let mut scratch = [0u8; 64];
    hs.read_message(&sealed[..48], &mut scratch)
        .map_err(|_| "sealed request does not open".to_string())?;
    let mut t = hs.into_transport_mode().map_err(|e| e.to_string())?;
    let mut rest = &sealed[48..];
    let mut out = Vec::with_capacity(rest.len());
    while !rest.is_empty() {
        if rest.len() < 4 {
            return Err("truncated chunk".into());
        }
        let len = u32::from_be_bytes([rest[0], rest[1], rest[2], rest[3]]) as usize;
        if len > rest.len() - 4 {
            return Err("truncated chunk".into());
        }
        let mut pt = vec![0u8; len];
        let n = t
            .read_message(&rest[4..4 + len], &mut pt)
            .map_err(|_| "sealed chunk does not open".to_string())?;
        out.extend_from_slice(&pt[..n]);
        rest = &rest[4 + len..];
    }
    Ok(out)
}

/// The request as it reached the account service.
#[derive(Debug, Deserialize)]
pub struct Envelope {
    pub token: String,
    #[serde(default)]
    pub query: String,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    /// Go `[]byte`: standard base64.
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub received_ms: i64,
}

impl Envelope {
    pub fn body_bytes(&self) -> Vec<u8> {
        base64::engine::general_purpose::STANDARD
            .decode(&self.body)
            .unwrap_or_default()
    }
}

/// `<data-dir>/cloud_webhooks.json`: ids already run, and counters for `connect status`.
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct Ledger {
    #[serde(default)]
    pub relay: String,
    #[serde(default)]
    pub seen: BTreeMap<i64, i64>,
    #[serde(default)]
    pub delivered: u64,
    #[serde(default)]
    pub last_id: Option<i64>,
    #[serde(default)]
    pub last_delivered_ms: Option<i64>,
    #[serde(default)]
    pub last_result: Option<String>,
    #[serde(default)]
    pub last_held_ms: Option<i64>,
}

impl Ledger {
    fn path(rt: &FondationRuntime) -> PathBuf {
        rt.store.data_dir().join("cloud_webhooks.json")
    }

    pub fn load(rt: &FondationRuntime) -> Self {
        std::fs::read(Self::path(rt))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    fn save(&self, rt: &FondationRuntime) {
        if let Ok(b) = serde_json::to_vec_pretty(self) {
            let _ = fondation_auth::write_atomic(&Self::path(rt), &b);
        }
    }

    /// Records `id` as run. False when it already was (a replay after a lost ack). Ids are
    /// per relay database, so a ledger written for another relay starts over.
    pub fn claim(&mut self, relay: &str, id: i64, now: i64) -> bool {
        if self.relay != relay {
            self.relay = relay.to_string();
            self.seen.clear();
        }
        self.seen.retain(|_, at| now - *at < SEEN_FOR_MS);
        if self.seen.contains_key(&id) {
            return false;
        }
        self.seen.insert(id, now);
        true
    }
}

struct Job {
    rt: Arc<FondationRuntime>,
    st: Arc<CloudState>,
    id: i64,
    sealed: Vec<u8>,
    created_ms: i64,
    out: crate::cloud_relay::Out,
}

fn worker() -> &'static mpsc::UnboundedSender<Job> {
    static TX: OnceLock<mpsc::UnboundedSender<Job>> = OnceLock::new();
    TX.get_or_init(|| {
        let (tx, mut rx) = mpsc::unbounded_channel::<Job>();
        tokio::spawn(async move {
            // One at a time: held requests run in the order the relay kept them.
            while let Some(job) = rx.recv().await {
                process(job).await;
            }
        });
        tx
    })
}

/// Relay message `{"type":"webhook","id":N,"sealed":"<b64url>","created_ms":...}`.
pub(crate) fn on_webhook(
    rt: &Arc<FondationRuntime>,
    st: &Arc<CloudState>,
    v: &Value,
    out: crate::cloud_relay::Out,
) {
    let (Some(id), Some(sealed)) = (
        v["id"].as_i64(),
        v["sealed"].as_str().and_then(certs::unb64),
    ) else {
        return;
    };
    let _ = worker().send(Job {
        rt: Arc::clone(rt),
        st: Arc::clone(st),
        id,
        sealed,
        created_ms: v["created_ms"].as_i64().unwrap_or(0),
        out,
    });
}

fn ack(out: &crate::cloud_relay::Out, id: i64, status: &str) {
    let _ = out.send(Message::Text(
        json!({ "type": "webhook_ack", "id": id, "status": status })
            .to_string()
            .into(),
    ));
}

async fn process(job: Job) {
    let relay = job.st.config().account_url;
    let first = {
        let mut l = Ledger::load(&job.rt);
        let first = l.claim(&relay, job.id, now_ms());
        if first {
            l.save(&job.rt);
        }
        first
    };
    if !first {
        ack(&job.out, job.id, "duplicate");
        return;
    }
    let host_id = host_id_of(&job.rt);
    let env = open(job.st.noise_private(), &host_id, &job.sealed)
        .and_then(|b| serde_json::from_slice::<Envelope>(&b).map_err(|e| e.to_string()));
    let env = match env {
        Ok(e) => e,
        Err(e) => {
            // Never openable: acknowledge so the relay stops sending it.
            warn!(webhook_id = job.id, error = %e, "held_webhook_unreadable");
            ack(&job.out, job.id, "unreadable");
            return;
        }
    };
    match deliver(&job.st, &env, job.id).await {
        Ok(status) => {
            let mut l = Ledger::load(&job.rt);
            l.delivered += 1;
            l.last_id = Some(job.id);
            l.last_delivered_ms = Some(now_ms());
            l.last_result = Some(status.clone());
            l.last_held_ms = Some((now_ms() - job.created_ms.max(env.received_ms)).max(0));
            l.save(&job.rt);
            info!(
                webhook_id = job.id,
                held_ms = l.last_held_ms.unwrap_or(0),
                status = %status,
                "held_webhook_delivered"
            );
            ack(&job.out, job.id, &status);
            // Re-read the relay's held count once the acknowledgement landed.
            let st = Arc::clone(&job.st);
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(400)).await;
                after_refresh(&st, &st.config());
            });
        }
        Err(e) => {
            // The local listener did not answer: forget the claim, the relay sends it again
            // after the next reconnect.
            let mut l = Ledger::load(&job.rt);
            l.seen.remove(&job.id);
            l.save(&job.rt);
            warn!(webhook_id = job.id, error = %e, "held_webhook_not_delivered");
        }
    }
}

/// Posts the request, unchanged, to this daemon's own webhook route.
async fn deliver(st: &CloudState, env: &Envelope, id: i64) -> Result<String, String> {
    let addr = st.tunnel_addr().ok_or("tunnel listener not ready")?;
    let token: String = env
        .token
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect();
    let mut url = format!("http://{addr}/api/hooks/{token}");
    if !env.query.is_empty() {
        url.push('?');
        url.push_str(&env.query);
    }
    // The tunnel secret tells the listener this request is the daemon's own (not a local
    // process that found the port).
    let mut req = st
        .http()
        .post(url)
        .header("x-fondation-connect-webhook", id.to_string())
        // When the relay got it: a held request is checked against that time (SEC5).
        .header(
            crate::schedule_options::webhook_auth::RELAY_RECEIVED_HEADER,
            env.received_ms,
        )
        .header(
            crate::local_guard::TUNNEL_SECRET_HEADER,
            crate::local_guard::tunnel_secret(),
        );
    for (k, v) in &env.headers {
        if matches!(k.as_str(), "host" | "content-length" | "connection")
            || k.eq_ignore_ascii_case(crate::local_guard::TUNNEL_SECRET_HEADER)
            || k.eq_ignore_ascii_case(crate::schedule_options::webhook_auth::RELAY_RECEIVED_HEADER)
        {
            continue;
        }
        req = req.header(k.as_str(), v.as_str());
    }
    let resp = req
        .body(env.body_bytes())
        .send()
        .await
        .map_err(|e| e.to_string())?;
    let code = resp.status();
    let text = resp.text().await.unwrap_or_default();
    let status = serde_json::from_str::<Value>(&text)
        .ok()
        .and_then(|v| v["status"].as_str().map(str::to_string))
        .unwrap_or_else(|| {
            if code.is_success() {
                "accepted".into()
            } else if !text.trim().is_empty() && text.len() < 64 {
                text.trim().to_string()
            } else {
                format!("http_{}", code.as_u16())
            }
        });
    Ok(status)
}

// ── Account-side facts for `connect status` ──

fn info_cell() -> &'static Mutex<Option<Value>> {
    static INFO: OnceLock<Mutex<Option<Value>>> = OnceLock::new();
    INFO.get_or_init(|| Mutex::new(None))
}

/// Webhook base URL, held requests, host spaces and push availability, as the account
/// service last reported them, with the time of that contact.
pub fn account_info() -> Value {
    info_cell().lock().clone().unwrap_or(Value::Null)
}

/// Called after every successful `/v1/hosts/me`: records the contact and refreshes the
/// account facts in the background.
pub(crate) fn after_refresh(st: &CloudState, cfg: &CloudConfig) {
    let Some(token) = cfg.host_token.clone() else {
        return;
    };
    let url = format!("{}/v1/hosts/me/connect", cfg.account_url);
    let http = st.http().clone();
    {
        let mut cell = info_cell().lock();
        let mut v = cell.clone().unwrap_or_else(|| json!({}));
        v["last_contact_ms"] = json!(now_ms());
        *cell = Some(v);
    }
    tokio::spawn(async move {
        let Ok(resp) = http
            .get(url)
            .header("Authorization", format!("Host {token}"))
            .send()
            .await
        else {
            return;
        };
        if !resp.status().is_success() {
            return;
        }
        if let Ok(mut v) = resp.json::<Value>().await {
            v["last_contact_ms"] = json!(now_ms());
            *info_cell().lock() = Some(v);
        }
    });
}

/// `webhooks` in `/api/cloud/status`.
pub fn status_json(rt: &FondationRuntime, st: &CloudState) -> Value {
    let l = Ledger::load(rt);
    let base = account_info()["webhook_base"].as_str().map(str::to_string);
    json!({
        "relay_base": base,
        "held_on_relay": account_info()["webhooks_queued"],
        "delivered": l.delivered,
        "last_id": l.last_id,
        "last_delivered_ms": l.last_delivered_ms,
        "last_result": l.last_result,
        "last_held_ms": l.last_held_ms,
        "relay_online": st.relay_state() == "online",
    })
}

// ── CLI routes ──

#[derive(Clone)]
struct Ctx {
    rt: Arc<FondationRuntime>,
    st: Arc<CloudState>,
}

pub(crate) fn cli_router(rt: Arc<FondationRuntime>) -> Router {
    let st = crate::cloud_relay::state(&rt);
    Router::new()
        .route("/api/cloud/link-code", post(api_link_code))
        .route("/api/cloud/unlink", post(api_unlink))
        .with_state(Ctx { rt, st })
}

#[derive(Deserialize)]
struct LinkCodeBody {
    account_url: String,
    #[serde(default)]
    root_fingerprint: Option<String>,
}

/// Only this Mac, with the API token, links or unlinks it (SEC1, same rule as `/api/cloud/link`).
fn link_caller() -> Result<(), (StatusCode, Json<Value>)> {
    crate::cloud_relay::link_guard::check_link_caller()
        .map_err(|(s, m)| (s, Json(json!({ "error": { "message": m } }))))
}

fn api_error(msg: impl Into<String>) -> (StatusCode, Json<Value>) {
    (
        StatusCode::BAD_GATEWAY,
        Json(json!({ "error": { "message": msg.into() } })),
    )
}

/// `fondationd connect link`: asks the account service for a code that an approved device
/// types in Settings > Fondation Connect > Link a machine. The supervisor then polls until
/// the machine is approved and pins the account root it gets.
async fn api_link_code(
    State(c): State<Ctx>,
    Json(b): Json<LinkCodeBody>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    link_caller()?;
    let url = b.account_url.trim().trim_end_matches('/').to_string();
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err(api_error("The account address must start with https://."));
    }
    let cur = c.st.config();
    if cur.status == "linked" && cur.host_token.is_some() {
        return Err(api_error(
            "This machine is already linked. Run `fondationd connect unlink` first.",
        ));
    }
    let id = host_id_of(&c.rt);
    let pop = sign(
        &c.rt,
        &certs::proof_of_possession("host-link", &id, &certs::sha256(b"link")),
    );
    let body = json!({
        "name": machine_name(),
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "version": env!("CARGO_PKG_VERSION"),
        "noise_pub": certs::b64(&c.st.noise_public),
        "sign_pub": c.rt.identity.public_key_b64(),
        "pop_sig": pop,
    });
    let resp =
        c.st.http()
            .post(format!("{url}/v1/hosts/link"))
            .json(&body)
            .send()
            .await
            .map_err(|e| api_error(format!("Could not reach Fondation Connect at {url}: {e}")))?;
    let ok = resp.status().is_success();
    let v: Value = resp.json().await.unwrap_or(Value::Null);
    if !ok {
        return Err(api_error(
            v["error"]["message"]
                .as_str()
                .unwrap_or("Fondation Connect refused the link."),
        ));
    }
    let expires_ms = chrono::DateTime::parse_from_rfc3339(v["expires_at"].as_str().unwrap_or(""))
        .map(|d| d.timestamp_millis())
        .unwrap_or_else(|_| now_ms() + 10 * 60 * 1000);
    let mut cfg = c.st.config();
    cfg.account_url = url;
    cfg.host_token = v["host_token"].as_str().map(str::to_string);
    cfg.request_address = None;
    cfg.request_expires_ms = Some(expires_ms);
    cfg.expected_root_fingerprint = b.root_fingerprint.filter(|s| !s.trim().is_empty());
    cfg.root_device_id = None;
    cfg.root_sign_pub = None;
    cfg.status = "pending".into();
    c.st.save(cfg);
    let (code, code_v2) = crate::cloud_relay::own_codes(&c.rt, &c.st);
    Ok(Json(json!({
        "status": "pending",
        "code": code,
        "code_v2": code_v2,
        "host_id": id,
        "name": machine_name(),
        "expires_ms": expires_ms,
    })))
}

#[derive(Deserialize, Default)]
struct UnlinkBody {
    /// Forget the link here even when the account service cannot be reached.
    #[serde(default)]
    local_only: bool,
}

/// `fondationd connect unlink`: the machine leaves the account (its host space frees up and
/// its held webhooks are dropped), then forgets the link and ends every remote session.
async fn api_unlink(
    State(c): State<Ctx>,
    body: Option<Json<UnlinkBody>>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    link_caller()?;
    let b = body.map(|Json(b)| b).unwrap_or_default();
    let cfg = c.st.config();
    let mut remote = "skipped";
    if let (Some(token), false) = (cfg.host_token.clone(), b.local_only) {
        let r =
            c.st.http()
                .delete(format!("{}/v1/hosts/me", cfg.account_url))
                .header("Authorization", format!("Host {token}"))
                .timeout(Duration::from_secs(10))
                .send()
                .await;
        match r {
            Ok(resp) if resp.status().is_success() || resp.status() == StatusCode::NOT_FOUND => {
                remote = "removed";
            }
            Ok(resp) => {
                return Err(api_error(format!(
                    "Fondation Connect answered {}. Nothing changed. Run `fondationd connect unlink --local` to forget it here only.",
                    resp.status().as_u16()
                )));
            }
            Err(_) => {
                return Err(api_error(
                    "Could not reach Fondation Connect. Nothing changed. With `--local` this machine forgets the link, but it stays on your Fondation Connect account and keeps its host space. Deregister it in Settings > Fondation Connect to free it.",
                ));
            }
        }
    }
    c.st.forget_local();
    *info_cell().lock() = None;
    Ok(Json(json!({ "unlinked": true, "account": remote })))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unhex(s: &str) -> Vec<u8> {
        (0..s.len() / 2)
            .map(|i| u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).unwrap())
            .collect()
    }

    /// Same bytes as `services/account/internal/sealed/testdata/webhook_vector.json`.
    #[test]
    fn opens_the_go_vector() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../services/account/internal/sealed/testdata/webhook_vector.json"
        );
        let v: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        let private = unhex(v["host_private"].as_str().unwrap());
        let sealed = unhex(v["sealed"].as_str().unwrap());
        let host = v["host_id"].as_str().unwrap();
        let plain = open(&private, host, &sealed).unwrap();
        assert_eq!(plain, v["plaintext"].as_str().unwrap().as_bytes());
        let env: Envelope = serde_json::from_slice(&plain).unwrap();
        assert_eq!(env.token, "whk_test");
        assert_eq!(env.body_bytes(), b"hello");
        // Bound to the host: another prologue does not open it, nor a flipped bit.
        assert!(open(&private, "host_other", &sealed).is_err());
        let mut bad = sealed.clone();
        *bad.last_mut().unwrap() ^= 1;
        assert!(open(&private, host, &bad).is_err());
    }

    #[test]
    fn ledger_runs_each_id_once_per_relay() {
        let mut l = Ledger::default();
        assert!(l.claim("https://a", 1, 1_000));
        assert!(l.claim("https://a", 2, 1_000));
        assert!(!l.claim("https://a", 1, 2_000), "replayed id runs again");
        // Older than the hold window: forgotten.
        assert!(l.claim("https://a", 1, 1_000 + SEEN_FOR_MS + 1));
        // Another relay database: ids start over.
        assert!(l.claim("https://b", 2, 3_000));
        assert_eq!(l.seen.len(), 1);
    }

    /// `fondationd connect link` prints the code of this machine's keys, whatever code the
    /// account service answers with.
    #[tokio::test]
    async fn the_link_code_comes_from_this_machines_keys() {
        let app = Router::new().route(
            "/v1/hosts/link",
            post(|| async {
                Json(json!({
                    "host_token": "fht_test", "expires_at": "2099-01-01T00:00:00Z",
                    "code": "0000-0000", "code_v2": "0000-0000-0000-0",
                }))
            }),
        );
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let account_url = format!("http://{}", l.local_addr().unwrap());
        tokio::spawn(async move {
            let _ = axum::serve(l, app).await;
        });
        let dir = tempfile::tempdir().unwrap();
        let rt = crate::cloud_relay::tests::test_runtime(dir.path());
        let st = CloudState::load(dir.path());
        let sign = crate::cloud_relay::host_sign_pub(&rt);
        let body = LinkCodeBody {
            account_url,
            root_fingerprint: None,
        };
        let ctx = Ctx {
            rt,
            st: Arc::clone(&st),
        };
        let Json(v) = api_link_code(State(ctx), Json(body)).await.unwrap();
        assert_eq!(v["code"], certs::approval_code(&sign, &st.noise_public));
        assert_eq!(
            v["code_v2"],
            certs::approval_code_v2(&sign, &st.noise_public)
        );
    }
}
