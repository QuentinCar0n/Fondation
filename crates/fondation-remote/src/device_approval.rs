//! Device approval (: "A device wants to connect to <environment>" toast with
//! Approve / Deny / Review).
//!
//! When Settings > Sharing & access > "Approve new devices" asks for it (always by default, or
//! only outside the local network), a device that
//! uses a pairing link first files a connection request here: `POST /api/pair/exchange` files it
//! and keeps the link's ticket until the request is approved (local_guard/client_pairing.rs).
//! The request carries a short verification code the device also shows, so the person approves
//! only the device that shows the same code. The desktop app long polls `GET /api/pair/requests` and shows one toast per pending
//! request until it is approved, denied, or expires (5 minutes `remainingMs`).
//! When it does not, the request is approved at once.
//!
//! A Fondation Connect device whose certificate chains to the account root and that is approved
//! on the account no longer files a request here (the gate in `cloud_relay`): the account
//! already approved it, and it proves its owner is there with Face ID or Touch ID for each
//! sensitive session (presence.rs). Pairing links still go through this toast.

use std::collections::HashMap;
use std::sync::{Arc, OnceLock};

use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::Response;
use axum::routing::{get, post};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::local_guard::{RequestAuth, current_request_auth};
use crate::long_poll::WaitQuery;
use crate::{FondationRuntime, now_ms};

/// How long a pending request stays valid.
pub const REQUEST_TTL_MS: i64 = 5 * 60 * 1000;

/// Longest device label kept, in characters (the label comes from the device, unchecked).
pub const MAX_DEVICE_LABEL: usize = 80;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DeviceRequest {
    pub id: String,
    /// Device label as the device describes itself, e.g. "iPhone 17 Pro (Safari)".
    pub device: String,
    pub verification_code: String,
    /// The 13-character approval code of a Fondation Connect device. `verification_code` then
    /// holds the 8-character form, for apps before it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verification_code_v2: Option<String>,
    pub created_ms: i64,
    pub expires_ms: i64,
    /// "pending" | "approved" | "denied" | "expired"
    pub status: String,
}

#[derive(Default)]
pub struct DeviceRequests {
    map: Mutex<HashMap<String, DeviceRequest>>,
}

impl DeviceRequests {
    /// Files a request. With `require_approval` false it is approved at once.
    pub fn file(&self, device: &str, require_approval: bool, now: i64) -> DeviceRequest {
        let id = format!("pair_{}", &uuid::Uuid::new_v4().simple().to_string()[..12]);
        let digits = uuid::Uuid::new_v4().as_u128() % 1_000_000;
        let device: String = device
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(MAX_DEVICE_LABEL)
            .collect();
        let device = if device.trim().is_empty() {
            "Unknown device".to_string()
        } else {
            device.trim().to_string()
        };
        let req = DeviceRequest {
            id: id.clone(),
            device,
            verification_code: format!("{digits:06}"),
            verification_code_v2: None,
            created_ms: now,
            expires_ms: now + REQUEST_TTL_MS,
            status: if require_approval {
                "pending".into()
            } else {
                "approved".into()
            },
        };
        self.map.lock().insert(id, req.clone());
        req
    }

    fn expire(&self, now: i64) {
        for r in self.map.lock().values_mut() {
            if r.status == "pending" && r.expires_ms <= now {
                r.status = "expired".into();
            }
        }
    }

    /// Pending requests, oldest first.
    pub fn pending(&self, now: i64) -> Vec<DeviceRequest> {
        self.expire(now);
        let mut v: Vec<DeviceRequest> = self
            .map
            .lock()
            .values()
            .filter(|r| r.status == "pending")
            .cloned()
            .collect();
        v.sort_by_key(|r| r.created_ms);
        v
    }

    pub fn get(&self, id: &str, now: i64) -> Option<DeviceRequest> {
        self.expire(now);
        self.map.lock().get(id).cloned()
    }

    /// Approves or denies a pending request. Errors when unknown or no longer pending.
    pub fn decide(&self, id: &str, approve: bool, now: i64) -> Result<DeviceRequest, String> {
        self.expire(now);
        let mut m = self.map.lock();
        let r = m
            .get_mut(id)
            .ok_or_else(|| "Unknown device request.".to_string())?;
        if r.status != "pending" {
            return Err(format!("This request is already {}.", r.status));
        }
        r.status = if approve {
            "approved".into()
        } else {
            "denied".into()
        };
        Ok(r.clone())
    }
}

impl DeviceRequests {
    /// Files a pending request whose code is the device's Fondation Connect approval code,
    /// so the Mac toast and the device show the same code.
    pub fn file_with_code(
        &self,
        device: &str,
        code: &str,
        code_v2: &str,
        now: i64,
    ) -> DeviceRequest {
        let mut req = self.file(device, true, now);
        req.verification_code = code.to_string();
        req.verification_code_v2 = Some(code_v2.to_string());
        self.map.lock().insert(req.id.clone(), req.clone());
        req
    }
}

/// A Fondation Connect device waits for approval on this machine (cloud_relay.rs).
pub fn file_relay_request(device: &str, code: &str, code_v2: &str, now: i64) -> DeviceRequest {
    requests().file_with_code(device, code, code_v2, now)
}

/// A device redeeming a pairing link waits for approval on this machine (client_pairing.rs).
pub fn file_link_request(device: &str, now: i64) -> DeviceRequest {
    requests().file(device, true, now)
}

/// A request filed by `file_link_request`, with its verification code.
pub fn request(id: &str) -> Option<DeviceRequest> {
    requests().get(id, now_ms())
}

/// Status of a request filed by `file_relay_request` or `file_link_request`.
pub fn relay_request_status(id: &str) -> Option<String> {
    requests().get(id, now_ms()).map(|r| r.status)
}

fn requests() -> &'static DeviceRequests {
    static R: OnceLock<DeviceRequests> = OnceLock::new();
    R.get_or_init(DeviceRequests::default)
}

#[derive(Deserialize)]
struct FileBody {
    #[serde(default)]
    device: String,
}

/// Whether a new device must be approved on the Mac (Settings > "Approve new devices"). A
/// settings read error asks for approval: the safe side.
pub(crate) fn require_approval(rt: &FondationRuntime, from_local_network: bool) -> bool {
    rt.store
        .get_settings()
        .map(|s| s.device_approval)
        .unwrap_or_default()
        .required(from_local_network)
}

/// A device files a connection request (the daemon-side trigger of the toast).
async fn api_file(
    State(rt): State<Arc<FondationRuntime>>,
    extensions: axum::http::Extensions,
    headers: HeaderMap,
    Json(b): Json<FileBody>,
) -> Json<DeviceRequest> {
    let local = crate::local_guard::from_local_network(&extensions, &headers);
    Json(requests().file(&b.device, require_approval(&rt, local), now_ms()))
}

/// Pending requests. Long polled (`?wait=` + `If-None-Match`, see [`crate::long_poll`]); the
/// `ETag` covers the request ids only, as `remaining_ms` changes on every read.
async fn api_pending(headers: HeaderMap, Query(wait): Query<WaitQuery>) -> Response {
    crate::long_poll::respond_keyed(&headers, &wait, || {
        let now = now_ms();
        let pending = requests().pending(now);
        let ids: Vec<String> = pending.iter().map(|r| r.id.clone()).collect();
        let items: Vec<Value> = pending
            .into_iter()
            .map(|r| {
                let remaining = (r.expires_ms - now).max(0);
                let mut v = serde_json::to_value(r).unwrap_or(Value::Null);
                v["remaining_ms"] = json!(remaining);
                v
            })
            .collect();
        (ids, json!({ "requests": items }))
    })
    .await
}

async fn api_get(Path(id): Path<String>) -> Result<Json<DeviceRequest>, (StatusCode, String)> {
    requests()
        .get(&id, now_ms())
        .map(Json)
        .ok_or((StatusCode::NOT_FOUND, "Unknown device request.".into()))
}

/// Approving or denying a device is for the Mac app only: refused through the Connect tunnel
/// (403, a connected phone does not approve a new device) and without the API token (401, a
/// local process that cannot read the token does not approve one either).
fn decision_refused() -> Option<(StatusCode, String)> {
    match current_request_auth() {
        Some(RequestAuth::Token) => None,
        Some(RequestAuth::Tunnel | RequestAuth::Client(_)) => {
            tracing::warn!(via = "tunnel", "device_request_decision_refused");
            Some((
                StatusCode::FORBIDDEN,
                "Device requests can only be answered on this machine.".into(),
            ))
        }
        Some(RequestAuth::NoToken) | None => {
            tracing::warn!(via = "local", "device_request_decision_refused");
            Some((
                StatusCode::UNAUTHORIZED,
                "Answering a device request needs the Fondation API token (Authorization: Bearer)."
                    .into(),
            ))
        }
    }
}

async fn api_approve(Path(id): Path<String>) -> Result<Json<DeviceRequest>, (StatusCode, String)> {
    if let Some(refused) = decision_refused() {
        return Err(refused);
    }
    requests()
        .decide(&id, true, now_ms())
        .map(Json)
        .map_err(|e| (StatusCode::CONFLICT, e))
}

async fn api_deny(Path(id): Path<String>) -> Result<Json<DeviceRequest>, (StatusCode, String)> {
    if let Some(refused) = decision_refused() {
        return Err(refused);
    }
    requests()
        .decide(&id, false, now_ms())
        .map(Json)
        .map_err(|e| (StatusCode::CONFLICT, e))
}

pub fn device_approval_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/pair/requests", get(api_pending).post(api_file))
        .route("/api/pair/requests/{id}", get(api_get))
        .route("/api/pair/requests/{id}/approve", post(api_approve))
        .route("/api/pair/requests/{id}/deny", post(api_deny))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_request_pending_then_approved_or_denied() {
        let r = DeviceRequests::default();
        let a = r.file("iPhone (Safari)", true, 1_000);
        assert_eq!(a.status, "pending");
        assert_eq!(a.verification_code.len(), 6);
        let b = r.file("  ", true, 2_000);
        assert_eq!(b.device, "Unknown device");
        assert_eq!(
            r.pending(3_000)
                .iter()
                .map(|x| x.id.clone())
                .collect::<Vec<_>>(),
            vec![a.id.clone(), b.id.clone()]
        );
        assert_eq!(r.decide(&a.id, true, 3_000).unwrap().status, "approved");
        assert!(r.decide(&a.id, false, 3_000).is_err());
        assert_eq!(r.decide(&b.id, false, 3_000).unwrap().status, "denied");
        assert!(r.pending(3_000).is_empty());
    }

    /// A Connect device's request carries both forms of its approval code; a pairing request
    /// has its 6 digits only.
    #[test]
    fn a_connect_request_carries_both_codes() {
        let r = DeviceRequests::default();
        let filed = r.file_with_code("iPhone", "QYBE-BVNM", "783A-MRRV-TGP8-1", 1_000);
        let v = serde_json::to_value(&r.pending(2_000)[0]).unwrap();
        assert_eq!(v["id"], filed.id.as_str());
        assert_eq!(v["verification_code"], "QYBE-BVNM");
        assert_eq!(v["verification_code_v2"], "783A-MRRV-TGP8-1");
        let pairing = serde_json::to_value(r.file("iPad", true, 1_000)).unwrap();
        assert!(pairing.get("verification_code_v2").is_none(), "{pairing}");
    }

    #[test]
    fn device_label_is_bounded() {
        let r = DeviceRequests::default();
        let long = "x".repeat(10_000);
        assert_eq!(
            r.file(&long, true, 0).device.chars().count(),
            MAX_DEVICE_LABEL
        );
        assert_eq!(r.file("iPad\n\u{7}Pro", true, 0).device, "iPadPro");
    }

    /// Approve and deny need the API token: refused without it and through the tunnel.
    #[tokio::test]
    async fn decisions_need_the_api_token() {
        use axum::body::Body;
        use axum::http::Request;
        use tower::ServiceExt;
        let app = || {
            Router::new()
                .route("/api/pair/requests/{id}/approve", post(api_approve))
                .route("/api/pair/requests/{id}/deny", post(api_deny))
        };
        let req = |id: &str, verb: &str| {
            Request::builder()
                .method("POST")
                .uri(format!("/api/pair/requests/{id}/{verb}"))
                .header("host", "127.0.0.1")
                .body(Body::empty())
                .unwrap()
        };
        let a = requests().file("Test phone", true, now_ms());
        // No guard verdict: refused (fails closed).
        let resp = app().oneshot(req(&a.id, "approve")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
        let guard = std::sync::Arc::new(crate::local_guard::Guard::new(
            Some("0123456789abcdef0123456789abcdef".into()),
            vec![],
        ));
        let guarded = |r: Router| {
            r.layer(axum::middleware::from_fn_with_state(
                std::sync::Arc::clone(&guard),
                crate::local_guard::enforce,
            ))
        };
        // Through the tunnel: refused.
        let resp = guarded(app())
            .layer(axum::middleware::from_fn(crate::local_guard::mark_tunnel))
            .oneshot(req(&a.id, "approve"))
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::FORBIDDEN);
        // Local without the token: refused.
        let resp = guarded(app()).oneshot(req(&a.id, "deny")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(requests().get(&a.id, now_ms()).unwrap().status, "pending");
        // The Mac app, with the token.
        let mut with_token = req(&a.id, "approve");
        with_token.headers_mut().insert(
            "authorization",
            "Bearer 0123456789abcdef0123456789abcdef".parse().unwrap(),
        );
        let resp = guarded(app()).oneshot(with_token).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(requests().get(&a.id, now_ms()).unwrap().status, "approved");
    }

    #[test]
    fn device_request_auto_approved_when_setting_off_and_expires() {
        let r = DeviceRequests::default();
        assert_eq!(r.file("Mac", false, 0).status, "approved");
        let p = r.file("iPad", true, 0);
        assert_eq!(r.pending(REQUEST_TTL_MS - 1).len(), 1);
        assert!(r.pending(REQUEST_TTL_MS).is_empty());
        assert_eq!(r.get(&p.id, REQUEST_TTL_MS).unwrap().status, "expired");
        assert!(r.decide(&p.id, true, REQUEST_TTL_MS).is_err());
    }
}
