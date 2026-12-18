//! Credentials this daemon holds for linked machines (SEC1: a linked daemon needs a token too).
//!
//! `<data>/peer-tokens.json` (mode 0600) maps an environment id to the bearer token that machine
//! accepts: a paired client token (`fct_...`). `/api/peers` never returns it.
//!
//! - `POST /api/peers` takes the link plus, optionally, `token` (given by the other machine,
//!   e.g. a link-back) or `pairing_secret` (the `#secret=` of a pairing link). With a secret this
//!   daemon redeems it at `{endpoint}/api/pair/exchange`; when that machine asks its user to
//!   approve, the answer is 202 with `request_id`, and the caller posts again with it.
//! - Every call to a linked machine goes through [`client`], which sends the stored token.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use fondation_protocol::PeerLink;
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

pub const FILE: &str = "peer-tokens.json";

static LOCK: Mutex<()> = Mutex::new(());

fn path(data_dir: &Path) -> PathBuf {
    data_dir.join(FILE)
}

fn read(data_dir: &Path) -> HashMap<String, String> {
    std::fs::read(path(data_dir))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn write(data_dir: &Path, map: &HashMap<String, String>) -> std::io::Result<()> {
    let bytes = serde_json::to_vec_pretty(map).map_err(std::io::Error::other)?;
    // Temporary file at 0600, renamed over the old one.
    fondation_auth::write_atomic(&path(data_dir), &bytes).map_err(|e| match e {
        fondation_auth::AuthError::Io(e) => e,
        other => std::io::Error::other(other.to_string()),
    })
}

/// The token stored for `env_id`.
pub fn get(data_dir: &Path, env_id: &str) -> Option<String> {
    read(data_dir).remove(env_id)
}

pub fn set(data_dir: &Path, env_id: &str, token: &str) -> std::io::Result<()> {
    let _g = LOCK.lock();
    let mut map = read(data_dir);
    map.insert(env_id.to_string(), token.to_string());
    write(data_dir, &map)
}

pub fn remove(data_dir: &Path, env_id: &str) {
    let _g = LOCK.lock();
    let mut map = read(data_dir);
    if map.remove(env_id).is_some() {
        let _ = write(data_dir, &map);
    }
}

/// An HTTP client for the linked machine `env_id`, sending its stored token.
pub fn client(rt: &FondationRuntime, env_id: &str, timeout: Duration) -> Option<reqwest::Client> {
    let mut headers = reqwest::header::HeaderMap::new();
    if let Some(token) = get(rt.store.data_dir(), env_id)
        && let Ok(v) = format!("Bearer {token}").parse()
    {
        headers.insert(reqwest::header::AUTHORIZATION, v);
    }
    reqwest::Client::builder()
        .timeout(timeout)
        .default_headers(headers)
        .build()
        .ok()
}

/// A client token of this daemon for the linked machine `peer_name`, sent with a link-back.
pub fn mint_for_peer(rt: &FondationRuntime, peer_name: &str) -> Option<(String, String)> {
    let clients = crate::local_guard::client_tokens::for_data_dir(rt.store.data_dir());
    let label = format!("Linked machine: {peer_name}");
    let scopes = fondation_protocol::AuthScope::ALL.to_vec();
    clients
        .create(&label, scopes)
        .ok()
        .map(|(token, info)| (token, info.id))
}

/// Revokes a client minted by [`mint_for_peer`] when the link-back failed.
pub fn revoke_minted(rt: &FondationRuntime, client_id: &str) {
    let clients = crate::local_guard::client_tokens::for_data_dir(rt.store.data_dir());
    let _ = clients.revoke(client_id);
}

pub(crate) async fn api_list_peers(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<PeerLink>>, (StatusCode, String)> {
    rt.store
        .list_peer_links()
        .map(Json)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

#[derive(Deserialize)]
pub(crate) struct PeerUpsert {
    #[serde(flatten)]
    link: PeerLink,
    #[serde(default)]
    token: Option<String>,
    #[serde(default)]
    pairing_secret: Option<String>,
    #[serde(default)]
    request_id: Option<String>,
}

/// What redeeming a pairing secret at the other machine gave.
enum Exchange {
    Token(String),
    Pending(Value),
    Refused(String),
}

async fn exchange(endpoint: &str, secret: &str, request_id: Option<&str>) -> Exchange {
    let base = endpoint.trim().trim_end_matches('/');
    let Ok(c) = reqwest::Client::builder()
        .timeout(Duration::from_secs(8))
        .build()
    else {
        return Exchange::Refused("unreachable".into());
    };
    let body = json!({ "secret": secret, "request_id": request_id });
    let Ok(resp) = c
        .post(format!("{base}/api/pair/exchange"))
        .json(&body)
        .send()
        .await
    else {
        return Exchange::Refused("unreachable".into());
    };
    let status = resp.status();
    let v: Value = resp.json().await.unwrap_or(Value::Null);
    match v.get("token").and_then(Value::as_str) {
        Some(t) if status.is_success() => Exchange::Token(t.to_string()),
        _ if status == reqwest::StatusCode::ACCEPTED => Exchange::Pending(v),
        _ => Exchange::Refused(
            v.pointer("/error/message")
                .or_else(|| v.get("error"))
                .and_then(Value::as_str)
                .unwrap_or("refused")
                .to_string(),
        ),
    }
}

pub(crate) async fn api_upsert_peer(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<PeerUpsert>,
) -> Response {
    let peer = body.link;
    if let Err(e) = rt.store.upsert_peer_link(&peer, now_ms()) {
        return (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response();
    }
    let data_dir = rt.store.data_dir();
    let token = body.token.filter(|t| !t.trim().is_empty());
    let secret = body.pairing_secret.filter(|s| !s.trim().is_empty());
    let mut out = serde_json::to_value(&peer).unwrap_or_default();
    let credential = match (token, secret) {
        (Some(t), _) => Exchange::Token(t),
        (None, Some(s)) => exchange(&peer.endpoint, &s, body.request_id.as_deref()).await,
        (None, None) => {
            let known = get(data_dir, &peer.environment_id).is_some();
            out["credential"] = json!(if known { "saved" } else { "missing" });
            return Json(out).into_response();
        }
    };
    match credential {
        Exchange::Token(t) => {
            if let Err(e) = set(data_dir, &peer.environment_id, t.trim()) {
                tracing::warn!(error = %e, "peer_token_not_saved");
                return (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response();
            }
            out["credential"] = json!("saved");
            Json(out).into_response()
        }
        Exchange::Pending(v) => {
            out["credential"] = json!("pending");
            out["request_id"] = v["request_id"].clone();
            out["verification_code"] = v["verification_code"].clone();
            (StatusCode::ACCEPTED, Json(out)).into_response()
        }
        Exchange::Refused(why) => {
            out["credential"] = json!("refused");
            out["detail"] = json!(why);
            Json(out).into_response()
        }
    }
}

pub(crate) async fn api_delete_peer(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(env_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    rt.store
        .delete_peer_link(&env_id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    remove(rt.store.data_dir(), &env_id);
    Ok(Json(json!({ "deleted": env_id })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokens_are_kept_per_machine_and_forgotten() {
        let dir = tempfile::tempdir().unwrap();
        set(dir.path(), "env_b", "fct_b").unwrap();
        set(dir.path(), "env_c", "fct_c").unwrap();
        assert_eq!(get(dir.path(), "env_b").as_deref(), Some("fct_b"));
        remove(dir.path(), "env_b");
        assert_eq!(get(dir.path(), "env_b"), None);
        assert_eq!(get(dir.path(), "env_c").as_deref(), Some("fct_c"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join(FILE))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
    }
}
