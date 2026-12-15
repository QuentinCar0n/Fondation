//! Device approval (T3 parity: "A device wants to connect to <environment>" toast with
//! Approve / Deny / Review).
//!
//! When Settings > Sharing & access > "Require approval for new devices" is on, a device that
//! uses a pairing link first files a connection request here. The request carries a short
//! verification code the device also shows, so the person approves only the device that shows
//! the same code. The desktop app long polls `GET /api/pair/requests` and shows one toast per pending
//! request until it is approved, denied, or expires (5 minutes, like T3's `remainingMs`).
//! When the setting is off the request is approved at once.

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

use crate::long_poll::WaitQuery;
use crate::{FondationRuntime, now_ms};

/// How long a pending request stays valid (T3 shows the remaining time as the toast timeout).
pub const REQUEST_TTL_MS: i64 = 5 * 60 * 1000;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DeviceRequest {
    pub id: String,
    /// Device label as the device describes itself, e.g. "iPhone 17 Pro (Safari)".
    pub device: String,
    pub verification_code: String,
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
        let device = if device.trim().is_empty() {
            "Unknown device".to_string()
        } else {
            device.trim().to_string()
        };
        let req = DeviceRequest {
            id: id.clone(),
            device,
            verification_code: format!("{digits:06}"),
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
    pub fn file_with_code(&self, device: &str, code: &str, now: i64) -> DeviceRequest {
        let mut req = self.file(device, true, now);
        req.verification_code = code.to_string();
        if let Some(r) = self.map.lock().get_mut(&req.id) {
            r.verification_code = code.to_string();
        }
        req
    }
}

/// A Fondation Connect device waits for approval on this machine (cloud_relay.rs).
pub fn file_relay_request(device: &str, code: &str, now: i64) -> DeviceRequest {
    requests().file_with_code(device, code, now)
}

#[cfg(test)]
pub fn decide_for_test(id: &str, approve: bool) {
    let _ = requests().decide(id, approve, now_ms());
}

/// Status of a request filed by `file_relay_request`.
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

fn require_approval(rt: &FondationRuntime) -> bool {
    rt.store
        .get_settings()
        .map(|s| s.require_device_approval)
        .unwrap_or(false)
}

/// A device files a connection request (the daemon-side trigger of the T3 toast).
async fn api_file(
    State(rt): State<Arc<FondationRuntime>>,
    Json(b): Json<FileBody>,
) -> Json<DeviceRequest> {
    Json(requests().file(&b.device, require_approval(&rt), now_ms()))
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

async fn api_approve(Path(id): Path<String>) -> Result<Json<DeviceRequest>, (StatusCode, String)> {
    requests()
        .decide(&id, true, now_ms())
        .map(Json)
        .map_err(|e| (StatusCode::CONFLICT, e))
}

async fn api_deny(Path(id): Path<String>) -> Result<Json<DeviceRequest>, (StatusCode, String)> {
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
