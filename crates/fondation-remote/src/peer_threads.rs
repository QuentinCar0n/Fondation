//! T3 `LinkedThreadSheet`: a thread on a linked environment, read through this daemon's link to it.
//! The app never connects to the linked environment; this daemon fetches the page from the peer's
//! endpoint and passes it on unchanged (`GET /api/peers/{env_id}/threads/{thread_id}`).

use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::FondationRuntime;

#[derive(Deserialize)]
pub struct PeerPageQuery {
    before_ordinal: Option<u64>,
    limit: Option<u32>,
}

pub fn peer_threads_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route(
            "/api/peers/{env_id}/threads/{thread_id}",
            get(api_peer_thread_page),
        )
        .with_state(rt)
}

/// Peer URL of one thread page, or `None` when the endpoint is not an http(s) address.
pub fn peer_page_url(
    endpoint: &str,
    thread_id: &str,
    before: Option<u64>,
    limit: u32,
) -> Option<String> {
    let base = endpoint.trim().trim_end_matches('/');
    if !(base.starts_with("http://") || base.starts_with("https://")) {
        return None;
    }
    let tid: String = thread_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect();
    if tid.is_empty() {
        return None;
    }
    let mut url = format!("{base}/api/threads/{tid}?limit={limit}");
    if let Some(b) = before {
        url.push_str(&format!("&before_ordinal={b}"));
    }
    Some(url)
}

fn failure(status: StatusCode, code: &str, label: &str) -> (StatusCode, Json<Value>) {
    (status, Json(json!({ "error": code, "label": label })))
}

async fn api_peer_thread_page(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((env_id, thread_id)): AxumPath<(String, String)>,
    Query(q): Query<PeerPageQuery>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let peers = rt.store.list_peer_links().unwrap_or_default();
    let Some(peer) = peers.into_iter().find(|p| p.environment_id == env_id) else {
        return Err(failure(StatusCode::NOT_FOUND, "not_linked", &env_id));
    };
    let Some(url) = peer_page_url(
        &peer.endpoint,
        &thread_id,
        q.before_ordinal,
        q.limit.unwrap_or(80).min(200),
    ) else {
        return Err(failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name));
    };
    let timeout = std::time::Duration::from_secs(8);
    let client = crate::peer_tokens::client(&rt, &peer.environment_id, timeout)
        .ok_or_else(|| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))?;
    let resp = client
        .get(&url)
        .send()
        .await
        .map_err(|_| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))?;
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Err(failure(
            StatusCode::NOT_FOUND,
            "thread_not_found",
            &peer.name,
        ));
    }
    if !resp.status().is_success() {
        return Err(failure(StatusCode::BAD_GATEWAY, "peer_error", &peer.name));
    }
    resp.json::<Value>()
        .await
        .map(Json)
        .map_err(|_| failure(StatusCode::BAD_GATEWAY, "peer_error", &peer.name))
}

#[cfg(test)]
mod tests {
    use super::peer_page_url;

    #[test]
    fn peer_page_url_keeps_to_http_and_clean_ids() {
        assert_eq!(
            peer_page_url("http://127.0.0.1:7800/", "thr_1", Some(4), 40).as_deref(),
            Some("http://127.0.0.1:7800/api/threads/thr_1?limit=40&before_ordinal=4")
        );
        assert_eq!(peer_page_url("quic://host", "thr_1", None, 40), None);
        assert_eq!(
            peer_page_url("https://h.ts.net", "../x?y", None, 10).as_deref(),
            Some("https://h.ts.net/api/threads/xy?limit=10")
        );
    }
}
