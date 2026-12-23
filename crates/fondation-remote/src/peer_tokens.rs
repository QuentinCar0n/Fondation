//! Credentials this daemon holds for linked machines (SEC1: a linked daemon needs a token too).
//!
//! `<data>/peer-tokens.json` (mode 0600, on Windows an ACL for this account alone) maps an environment id to the bearer token that machine
//! accepts: a paired client token (`fct_...`). `/api/peers` never returns it.
//!
//! - `POST /api/peers` takes the link plus, optionally, `token` (given by the other machine,
//!   e.g. a link-back) or `pairing_secret` (the `#secret=` of a pairing link). With a secret this
//!   daemon redeems it at `{endpoint}/api/pair/exchange`; when that machine asks its user to
//!   approve, the answer is 202 with `request_id`, and the caller posts again with it.
//! - Every call to a linked machine goes through [`client`], which sends the stored token.
//! - A link-back token minted here ([`mint_for_peer`]) carries the scopes of the link's access
//!   level ([`scopes_for_access`]); `local_guard` checks them like any paired client's.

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

pub const FILE: &str = fondation_runtime::server::local_guard::PEER_TOKENS_FILE;

static LOCK: Mutex<()> = Mutex::new(());

fn path(data_dir: &Path) -> PathBuf {
    data_dir.join(FILE)
}

fn read(data_dir: &Path) -> HashMap<String, String> {
    #[cfg(windows)]
    {
        let file = path(data_dir);
        if file.exists()
            && let Err(e) = fondation_platform::secret_file::tighten(&file)
        {
            tracing::warn!(path = %file.display(), error = %e, "peer_tokens_not_private");
        }
    }
    std::fs::read(path(data_dir))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn write(data_dir: &Path, map: &HashMap<String, String>) -> std::io::Result<()> {
    let bytes = serde_json::to_vec_pretty(map).map_err(std::io::Error::other)?;
    // A private temporary file, renamed over the old one.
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

/// The client token scopes behind a link's access level: what the linked machine may do here.
/// Read-only stays read-only, full access (or no level, as before levels existed) gets every
/// scope, and the agent modes in between may run threads but not change settings, terminals,
/// files or source control directly.
pub fn scopes_for_access(access: Option<&str>) -> Vec<fondation_protocol::AuthScope> {
    match access {
        None | Some("full-access") => fondation_protocol::AuthScope::ALL.to_vec(),
        Some("approval-required" | "auto-accept-edits" | "auto") => {
            crate::settings_extras::scopes_for("read-only,threads")
        }
        // "read-only" and any level this build does not know.
        Some(_) => crate::settings_extras::scopes_for("read-only"),
    }
}

/// A client token of this daemon for the linked machine `peer_name`, sent with a link-back.
/// Its scopes follow the access level chosen for the link ([`scopes_for_access`]).
pub fn mint_for_peer(
    rt: &FondationRuntime,
    peer_name: &str,
    access: Option<&str>,
) -> Option<(String, String)> {
    let clients = crate::local_guard::client_tokens::for_data_dir(rt.store.data_dir());
    let label = format!("Linked machine: {peer_name}");
    clients
        .create(&label, scopes_for_access(access))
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
pub(crate) enum Exchange {
    Token(String),
    Pending(Value),
    Refused(String),
}

/// Redeems the `#secret=` of a pairing link at `{endpoint}/api/pair/exchange`.
pub(crate) async fn exchange(endpoint: &str, secret: &str, request_id: Option<&str>) -> Exchange {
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
    let (status, out) = upsert(
        &rt,
        &body.link,
        body.token,
        body.pairing_secret,
        body.request_id.as_deref(),
    )
    .await;
    if status.is_server_error() {
        let detail = out["detail"].as_str().unwrap_or_default().to_string();
        return (status, detail).into_response();
    }
    (status, Json(out)).into_response()
}

/// Saves the link `peer` and its credential: `token` as given, or the token a pairing `secret`
/// redeems at that machine. Answers 202 with `request_id` and `verification_code` while that
/// machine waits for its user to approve. Shared by `POST /api/peers` (the Mac's `upsertPeer`)
/// and the agent tool `fondation_environment_link` (`peer_link_agent.rs`).
pub(crate) async fn upsert(
    rt: &FondationRuntime,
    peer: &PeerLink,
    token: Option<String>,
    secret: Option<String>,
    request_id: Option<&str>,
) -> (StatusCode, Value) {
    if let Err(e) = rt.store.upsert_peer_link(peer, now_ms()) {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            json!({ "detail": e.to_string() }),
        );
    }
    let data_dir = rt.store.data_dir();
    let token = token.filter(|t| !t.trim().is_empty());
    let secret = secret.filter(|s| !s.trim().is_empty());
    let mut out = serde_json::to_value(peer).unwrap_or_default();
    let credential = match (token, secret) {
        (Some(t), _) => Exchange::Token(t),
        (None, Some(s)) => exchange(&peer.endpoint, &s, request_id).await,
        (None, None) => {
            let known = get(data_dir, &peer.environment_id).is_some();
            out["credential"] = json!(if known { "saved" } else { "missing" });
            return (StatusCode::OK, out);
        }
    };
    match credential {
        Exchange::Token(t) => {
            if let Err(e) = set(data_dir, &peer.environment_id, t.trim()) {
                tracing::warn!(error = %e, "peer_token_not_saved");
                return (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    json!({ "detail": e.to_string() }),
                );
            }
            out["credential"] = json!("saved");
            (StatusCode::OK, out)
        }
        Exchange::Pending(v) => {
            out["credential"] = json!("pending");
            out["request_id"] = v["request_id"].clone();
            out["verification_code"] = v["verification_code"].clone();
            (StatusCode::ACCEPTED, out)
        }
        Exchange::Refused(why) => {
            out["credential"] = json!("refused");
            out["detail"] = json!(why);
            (StatusCode::OK, out)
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
        #[cfg(windows)]
        {
            use fondation_platform::secret_file::is_private;
            let file = dir.path().join(FILE);
            assert!(is_private(&file).unwrap());
            // Written by an older version: private again once read.
            let bytes = std::fs::read(&file).unwrap();
            std::fs::remove_file(&file).unwrap();
            std::fs::write(&file, bytes).unwrap();
            assert!(!is_private(&file).unwrap());
            assert_eq!(get(dir.path(), "env_c").as_deref(), Some("fct_c"));
            assert!(is_private(&file).unwrap());
        }
    }

    #[test]
    fn link_back_scopes_follow_the_access_level() {
        use crate::local_guard::client_routes::refusal;
        use crate::local_guard::client_tokens::ClientGrant;
        use axum::http::Method;
        use fondation_protocol::AuthScope;
        let grant = |access: Option<&str>| ClientGrant {
            id: "cli_t".into(),
            label: "t".into(),
            scopes: scopes_for_access(access),
            revoked: Default::default(),
        };
        let read_only = grant(Some("read-only"));
        assert!(!read_only.scopes.contains(&AuthScope::OrchestrationOperate));
        assert!(refusal(&Method::GET, "/api/peers", &read_only).is_none());
        assert!(refusal(&Method::POST, "/api/threads/t/retry-turn", &read_only).is_some());
        assert!(refusal(&Method::POST, "/api/peers", &read_only).is_some());
        let auto = grant(Some("auto"));
        assert!(refusal(&Method::POST, "/api/threads/t/retry-turn", &auto).is_none());
        assert!(refusal(&Method::POST, "/api/settings", &auto).is_some());
        for full in [grant(Some("full-access")), grant(None)] {
            assert!(full.is_full());
            assert!(refusal(&Method::POST, "/api/peers", &full).is_none());
        }
        // A level this build does not know gets the least.
        assert_eq!(
            scopes_for_access(Some("root")),
            scopes_for_access(Some("read-only"))
        );
    }
}
