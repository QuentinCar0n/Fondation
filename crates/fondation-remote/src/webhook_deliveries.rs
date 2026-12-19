//! Webhook delivery log (T3 parity: ScheduledTaskWebhookDelivery, Settings > Scheduled tasks >
//! Deliveries). Every request to `POST /api/hooks/{token}` is recorded with its outcome, the
//! prompt it produced and the request itself (secret headers redacted, body capped). The log
//! lives in the KV row `schedule.<id>.deliveries`, newest first, capped at `MAX_DELIVERIES`.
//!
//! Routes: `GET /api/schedules/{id}/deliveries` (summaries) and
//! `GET /api/schedules/{id}/deliveries/{delivery_id}` (one delivery, with headers and body).

use std::collections::BTreeMap;
use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::get;
use axum::{Json, Router};
use fondation_store::FondationStore;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

pub const MAX_DELIVERIES: usize = 50;
/// Bodies above this size are cut (T3 `bodyTruncated`).
pub const MAX_BODY_BYTES: usize = 64 * 1024;
const REDACTED_HEADERS: &[&str] = &[
    "authorization",
    "cookie",
    "proxy-authorization",
    "x-api-key",
];

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebhookDelivery {
    pub id: String,
    pub task_id: String,
    /// RFC 3339.
    pub received_at: String,
    pub method: String,
    pub content_type: Option<String>,
    pub body_bytes: u64,
    /// accepted | dispatch_failed | duplicate | coalesced | rejected_signature | disabled |
    /// rate_limited | expired | filtered
    pub outcome: String,
    pub signature_verified: bool,
    #[serde(default)]
    pub pending_window: bool,
    #[serde(default)]
    pub missing_fields: Vec<String>,
    pub error: Option<String>,
    #[serde(default)]
    pub query: String,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub body_truncated: bool,
    pub rendered_prompt: Option<String>,
}

impl WebhookDelivery {
    /// A delivery for `task_id` built from the raw request. `secret_header` (the signature
    /// header, when the task checks one) is redacted with the usual credential headers.
    pub fn from_request(
        task_id: &str,
        headers: &HeaderMap,
        raw_query: &str,
        body: &[u8],
        secret_header: Option<&str>,
    ) -> Self {
        let mut map = BTreeMap::new();
        for (k, v) in headers.iter() {
            let name = k.as_str().to_ascii_lowercase();
            let redact = REDACTED_HEADERS.contains(&name.as_str())
                || secret_header.is_some_and(|h| h.eq_ignore_ascii_case(&name));
            let value = if redact {
                "[redacted]".to_string()
            } else {
                v.to_str().unwrap_or("").to_string()
            };
            map.insert(name, value);
        }
        let truncated = body.len() > MAX_BODY_BYTES;
        let shown = String::from_utf8_lossy(&body[..body.len().min(MAX_BODY_BYTES)]).into_owned();
        Self {
            id: format!("whd_{}", uuid::Uuid::new_v4().simple()),
            task_id: task_id.to_string(),
            received_at: chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
            method: "POST".into(),
            content_type: headers
                .get("content-type")
                .and_then(|v| v.to_str().ok())
                .map(str::to_string),
            body_bytes: body.len() as u64,
            outcome: "accepted".into(),
            signature_verified: false,
            pending_window: false,
            missing_fields: vec![],
            error: None,
            query: raw_query.to_string(),
            headers: map,
            body: shown,
            body_truncated: truncated,
            rendered_prompt: None,
        }
    }

    pub fn summary(&self) -> Value {
        json!({
            "id": self.id,
            "taskId": self.task_id,
            "receivedAt": self.received_at,
            "method": self.method,
            "contentType": self.content_type,
            "bodyBytes": self.body_bytes,
            "outcome": self.outcome,
            "signatureVerified": self.signature_verified,
            "pendingWindow": self.pending_window,
            "missingFields": self.missing_fields,
            "error": self.error,
        })
    }
}

pub fn deliveries_key(task_id: &str) -> String {
    format!("schedule.{task_id}.deliveries")
}

pub fn list(store: &FondationStore, task_id: &str) -> Vec<WebhookDelivery> {
    store
        .get_kv(&deliveries_key(task_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// Adds `d` at the head of the task's log and drops the oldest past `MAX_DELIVERIES`.
pub fn record(store: &FondationStore, d: &WebhookDelivery) {
    let mut all = list(store, &d.task_id);
    all.insert(0, d.clone());
    all.truncate(MAX_DELIVERIES);
    if let Ok(v) = serde_json::to_value(&all) {
        let _ = store.put_kv(&deliveries_key(&d.task_id), &v, now_ms());
    }
}

/// Changes one recorded delivery in place (a coalesce window that closed).
pub fn update(
    store: &FondationStore,
    task_id: &str,
    delivery_id: &str,
    change: impl FnOnce(&mut WebhookDelivery),
) {
    let mut all = list(store, task_id);
    if let Some(d) = all.iter_mut().find(|d| d.id == delivery_id) {
        change(d);
        if let Ok(v) = serde_json::to_value(&all) {
            let _ = store.put_kv(&deliveries_key(task_id), &v, now_ms());
        }
    }
}

pub fn forget(store: &FondationStore, task_id: &str) {
    let _ = store.delete_kv(&deliveries_key(task_id));
}

/// Placeholders of `tpl` that the request leaves empty (T3 `missingFields`).
pub fn missing_placeholders(tpl: &str, request: &Value) -> Vec<String> {
    let mut out: Vec<String> = vec![];
    let mut rest = tpl;
    while let Some(start) = rest.find("{{") {
        let after = &rest[start + 2..];
        let Some(end) = after.find("}}") else { break };
        let name = after[..end].trim().to_string();
        rest = &after[end + 2..];
        if name.is_empty() || name == "request" || out.contains(&name) {
            continue;
        }
        let filled = crate::schedule_options::render_template(&format!("{{{{{name}}}}}"), request);
        if filled.trim().is_empty() {
            out.push(name);
        }
    }
    out
}

async fn api_list(State(rt): State<Arc<FondationRuntime>>, Path(id): Path<String>) -> Json<Value> {
    let deliveries: Vec<Value> = list(&rt.store, &id)
        .iter()
        .map(WebhookDelivery::summary)
        .collect();
    Json(json!({ "deliveries": deliveries }))
}

async fn api_get(
    State(rt): State<Arc<FondationRuntime>>,
    Path((id, delivery_id)): Path<(String, String)>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let d = list(&rt.store, &id)
        .into_iter()
        .find(|d| d.id == delivery_id)
        .ok_or((StatusCode::NOT_FOUND, "delivery not found".into()))?;
    Ok(Json(json!({ "delivery": d })))
}

pub fn router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/schedules/{id}/deliveries", get(api_list))
        .route("/api/schedules/{id}/deliveries/{delivery_id}", get(api_get))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> (tempfile::TempDir, FondationStore) {
        let dir = tempfile::tempdir().unwrap();
        let s = FondationStore::open(dir.path()).unwrap();
        (dir, s)
    }

    #[test]
    fn records_newest_first_and_caps_the_log() {
        let (_d, s) = store();
        let h = HeaderMap::new();
        let mut first = String::new();
        for i in 0..(MAX_DELIVERIES + 5) {
            let d = WebhookDelivery::from_request("sch_1", &h, "", format!("{i}").as_bytes(), None);
            if i == 0 {
                first = d.id.clone();
            }
            record(&s, &d);
        }
        let all = list(&s, "sch_1");
        assert_eq!(all.len(), MAX_DELIVERIES);
        assert_eq!(all[0].body, format!("{}", MAX_DELIVERIES + 4));
        assert!(all.iter().all(|d| d.id != first));
        forget(&s, "sch_1");
        assert!(list(&s, "sch_1").is_empty());
    }

    #[test]
    fn redacts_credentials_and_truncates_large_bodies() {
        let mut h = HeaderMap::new();
        h.insert("authorization", "Bearer x".parse().unwrap());
        h.insert("x-hub-signature-256", "sha256=abc".parse().unwrap());
        h.insert("x-github-event", "push".parse().unwrap());
        let body = vec![b'a'; MAX_BODY_BYTES + 10];
        let d = WebhookDelivery::from_request("t", &h, "a=1", &body, Some("X-Hub-Signature-256"));
        assert_eq!(d.headers["authorization"], "[redacted]");
        assert_eq!(d.headers["x-hub-signature-256"], "[redacted]");
        assert_eq!(d.headers["x-github-event"], "push");
        assert!(d.body_truncated);
        assert_eq!(d.body.len(), MAX_BODY_BYTES);
        assert_eq!(d.body_bytes, (MAX_BODY_BYTES + 10) as u64);
        assert_eq!(d.query, "a=1");
    }

    #[test]
    fn update_changes_one_delivery() {
        let (_d, s) = store();
        let mut d = WebhookDelivery::from_request("t", &HeaderMap::new(), "", b"{}", None);
        d.pending_window = true;
        record(&s, &d);
        update(&s, "t", &d.id, |x| {
            x.pending_window = false;
            x.rendered_prompt = Some("go".into());
        });
        let got = &list(&s, "t")[0];
        assert!(!got.pending_window);
        assert_eq!(got.rendered_prompt.as_deref(), Some("go"));
    }

    #[test]
    fn lists_empty_placeholders() {
        let req = json!({ "body": { "a": "x", "b": "" }, "headers": {}, "query": {} });
        let m = missing_placeholders(
            "{{body.a}} {{body.b}} {{body.c}} {{request}} {{body.c}}",
            &req,
        );
        assert_eq!(m, vec!["body.b".to_string(), "body.c".to_string()]);
    }
}
