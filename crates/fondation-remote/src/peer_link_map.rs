//! T3 EnvironmentsMap / LinkSeveralEnvironments: links between machines, seen from this daemon.
//!
//! - `GET /api/peers/{env_id}/links`: the machines a linked environment links to itself (its own
//!   `/api/peers`), read through this daemon's link, so the map can draw arrows both ways and say
//!   "Linked both ways" or "Linked one way".
//! - `POST /api/peers/{env_id}/link-back`: asks that environment to link back to this one
//!   ("Also link each machine back to {source}", "Link back…"). The body gives the address the
//!   other machine should use for this one and the access its agents get here. With `target`,
//!   it asks that environment to link to another machine this daemon links to instead
//!   (T3 "{via} links to {target} at full access, so it gets the pairing code").
//! - `POST /api/peers/{env_id}/unlink`: asks that environment to forget its link to `target`
//!   (T3 map details "Forget").
//!
//! Calls to the linked machine send the token this daemon holds for it (`peer_tokens.rs`). A
//! link-back carries a credential for the machine to link to: a new client token of this daemon
//! with the scopes of the chosen access level (a read-only link hands back a read-only token), or
//! with `target`, a token `target` mints at that level on this daemon's request
//! (`peer_delegation.rs`).

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_protocol::PeerLink;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::FondationRuntime;

pub(crate) const ACCESS: [&str; 5] = [
    "read-only",
    "approval-required",
    "auto-accept-edits",
    "auto",
    "full-access",
];

pub fn peer_link_map_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/peers/{env_id}/links", get(api_peer_links))
        .route("/api/peers/{env_id}/link-back", post(api_link_back))
        .route("/api/peers/{env_id}/unlink", post(api_unlink))
        .with_state(Arc::clone(&rt))
        .merge(crate::peer_delegation::router(rt))
}

/// `{endpoint}/api/peers` of a linked environment, or `None` when the endpoint is not http(s).
pub fn peer_api_url(endpoint: &str) -> Option<String> {
    let base = endpoint.trim().trim_end_matches('/');
    if !(base.starts_with("http://") || base.starts_with("https://")) {
        return None;
    }
    Some(format!("{base}/api/peers"))
}

/// The link the other machine stores for this one. `None` when the address or access is unusable.
pub fn link_back_record(
    environment_id: &str,
    name: &str,
    endpoint: &str,
    pubkey: &str,
    access: Option<&str>,
    now_ms: i64,
) -> Option<PeerLink> {
    let endpoint = endpoint.trim().trim_end_matches('/');
    if !(endpoint.starts_with("http://") || endpoint.starts_with("https://")) {
        return None;
    }
    let access = match access {
        Some(a) if ACCESS.contains(&a) => Some(a.to_string()),
        Some(_) => return None,
        None => None,
    };
    Some(PeerLink {
        environment_id: environment_id.into(),
        name: name.into(),
        endpoint: endpoint.into(),
        host_pubkey_b64: pubkey.into(),
        status: "paired".into(),
        linked_at_ms: now_ms,
        access,
    })
}

fn failure(status: StatusCode, code: &str, detail: &str) -> (StatusCode, Json<Value>) {
    (status, Json(json!({ "error": code, "detail": detail })))
}

fn find_peer(rt: &FondationRuntime, env_id: &str) -> Result<PeerLink, (StatusCode, Json<Value>)> {
    rt.store
        .list_peer_links()
        .unwrap_or_default()
        .into_iter()
        .find(|p| p.environment_id == env_id)
        .ok_or_else(|| failure(StatusCode::NOT_FOUND, "not_linked", env_id))
}

/// A client for `peer`, sending the token this daemon holds for it (SEC1).
fn client(
    rt: &FondationRuntime,
    peer: &PeerLink,
) -> Result<reqwest::Client, (StatusCode, Json<Value>)> {
    let timeout = std::time::Duration::from_secs(8);
    crate::peer_tokens::client(rt, &peer.environment_id, timeout)
        .ok_or_else(|| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))
}

async fn api_peer_links(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(env_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let peer = find_peer(&rt, &env_id)?;
    let url = peer_api_url(&peer.endpoint)
        .ok_or_else(|| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))?;
    let resp = client(&rt, &peer)?
        .get(&url)
        .send()
        .await
        .map_err(|_| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))?;
    if !resp.status().is_success() {
        return Err(failure(StatusCode::BAD_GATEWAY, "peer_error", &peer.name));
    }
    let links: Vec<PeerLink> = resp
        .json()
        .await
        .map_err(|_| failure(StatusCode::BAD_GATEWAY, "peer_error", &peer.name))?;
    Ok(Json(json!({ "environment_id": env_id, "links": links })))
}

#[derive(Deserialize)]
struct LinkBackBody {
    /// Address of this daemon as the other machine reaches it (ignored with `target`).
    #[serde(default)]
    endpoint: String,
    /// Another machine this daemon links to: `env_id` links to it instead of to this daemon.
    target: Option<String>,
    /// Access the other machine's agents get here.
    access: Option<String>,
    /// Name the other machine shows for this one (defaults to this host's name).
    name: Option<String>,
}

async fn api_link_back(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(env_id): AxumPath<String>,
    Json(body): Json<LinkBackBody>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let peer = find_peer(&rt, &env_id)?;
    let mut target_peer = None;
    let record = match body.target.as_deref() {
        Some(target) if target != env_id => {
            let t = target_peer.insert(find_peer(&rt, target)?);
            link_back_record(
                &t.environment_id,
                &t.name,
                &t.endpoint,
                &t.host_pubkey_b64,
                body.access.as_deref(),
                crate::now_ms(),
            )
        }
        Some(_) => None,
        None => {
            let me = rt.descriptor();
            let name = body
                .name
                .filter(|n| !n.trim().is_empty())
                .unwrap_or(me.name);
            link_back_record(
                &me.environment_id,
                &name,
                &body.endpoint,
                &rt.identity.public_key_b64(),
                body.access.as_deref(),
                crate::now_ms(),
            )
        }
    }
    .ok_or_else(|| failure(StatusCode::BAD_REQUEST, "bad_request", "endpoint or access"))?;
    let url = peer_api_url(&peer.endpoint)
        .ok_or_else(|| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))?;
    // The credential the other machine uses for the machine it links to, limited to the link's
    // access level: a new client token of this daemon, or one `target` mints on request.
    let access = record.access.as_deref();
    let (token, minted, delegated) = match &target_peer {
        None => {
            let (t, id) = crate::peer_tokens::mint_for_peer(&rt, &peer.name, access)
                .ok_or_else(|| failure(StatusCode::INTERNAL_SERVER_ERROR, "token", &peer.name))?;
            (Some(t), Some(id), None)
        }
        Some(t) => {
            let got = crate::peer_delegation::token_for_target(&rt, t, &peer.name, access)
                .await
                .map_err(|(status, code, detail)| failure(status, code, &detail))?;
            (got.token, None, got.minted)
        }
    };
    let mut payload = serde_json::to_value(&record).unwrap_or_default();
    if let Some(t) = token {
        payload["token"] = json!(t);
    }
    let sent = client(&rt, &peer)?.post(&url).json(&payload).send().await;
    let ok = matches!(&sent, Ok(r) if r.status().is_success());
    if let (false, Some(id)) = (ok, minted.as_deref()) {
        crate::peer_tokens::revoke_minted(&rt, id);
    }
    if let (false, Some(id), Some(t)) = (ok, delegated.as_deref(), &target_peer) {
        crate::peer_delegation::revoke_at(&rt, t, id).await;
    }
    let resp = sent.map_err(|_| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))?;
    let status = resp.status();
    if status == reqwest::StatusCode::FORBIDDEN {
        // A managed policy on that machine keeps linked environments off.
        let detail = resp.text().await.unwrap_or_default();
        return Err(failure(StatusCode::FORBIDDEN, "refused", detail.trim()));
    }
    if !status.is_success() {
        return Err(failure(StatusCode::BAD_GATEWAY, "peer_error", &peer.name));
    }
    Ok(Json(json!({ "linked_back": env_id, "link": record })))
}

#[derive(Deserialize)]
struct UnlinkBody {
    target: String,
}

/// `{endpoint}/api/peers/{target}` of a linked environment, with a clean id.
pub fn peer_link_url(endpoint: &str, target: &str) -> Option<String> {
    let id: String = target
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect();
    if id.is_empty() {
        return None;
    }
    peer_api_url(endpoint).map(|u| format!("{u}/{id}"))
}

async fn api_unlink(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(env_id): AxumPath<String>,
    Json(body): Json<UnlinkBody>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let peer = find_peer(&rt, &env_id)?;
    let url = peer_link_url(&peer.endpoint, &body.target)
        .ok_or_else(|| failure(StatusCode::BAD_REQUEST, "bad_request", "target"))?;
    let resp = client(&rt, &peer)?
        .delete(&url)
        .send()
        .await
        .map_err(|_| failure(StatusCode::BAD_GATEWAY, "unreachable", &peer.name))?;
    if !resp.status().is_success() {
        return Err(failure(StatusCode::BAD_GATEWAY, "peer_error", &peer.name));
    }
    Ok(Json(json!({ "unlinked": body.target, "from": env_id })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn peer_api_url_keeps_to_http() {
        assert_eq!(
            peer_api_url("http://studio.local:7433/").as_deref(),
            Some("http://studio.local:7433/api/peers")
        );
        assert_eq!(peer_api_url("quic://studio.local:7433"), None);
        assert_eq!(peer_api_url("wss://remote.local:7433"), None);
    }

    #[test]
    fn peer_link_url_cleans_the_target() {
        assert_eq!(
            peer_link_url("https://h.ts.net", "env_b").as_deref(),
            Some("https://h.ts.net/api/peers/env_b")
        );
        assert_eq!(
            peer_link_url("https://h.ts.net", "../x").as_deref(),
            Some("https://h.ts.net/api/peers/x")
        );
        assert_eq!(peer_link_url("https://h.ts.net", "/.."), None);
    }

    #[test]
    fn link_back_record_checks_address_and_access() {
        let r = link_back_record(
            "env_a",
            "Mac",
            "http://10.0.0.2:7433/",
            "pk",
            Some("auto"),
            5,
        )
        .unwrap();
        assert_eq!(r.environment_id, "env_a");
        assert_eq!(r.endpoint, "http://10.0.0.2:7433");
        assert_eq!(r.access.as_deref(), Some("auto"));
        assert_eq!(r.status, "paired");
        assert!(link_back_record("env_a", "Mac", "ftp://x", "pk", None, 5).is_none());
        assert!(link_back_record("env_a", "Mac", "http://x", "pk", Some("root"), 5).is_none());
        assert!(
            link_back_record("env_a", "Mac", "http://x", "pk", None, 5)
                .unwrap()
                .access
                .is_none()
        );
    }
}
