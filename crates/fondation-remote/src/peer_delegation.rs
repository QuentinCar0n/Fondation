//! Link-back tokens limited to the link's access level, for a machine this daemon relays to.
//!
//! In a relayed link-back (`POST /api/peers/{B}/link-back` with `target` C), A asks B to link to
//! C. A holds a full client token for C, but B must only get the access level chosen for its
//! link. So A asks C to mint a client token with [`scopes_for_access`] and hands that one to B:
//!
//! - `POST /api/peer-tokens/delegated` `{ name, access }` on C: mints a client token for the
//!   machine `name` with the scopes of `access`, and answers `{ token, client_id, scopes }`.
//!   The caller needs full access (a full client token, or this machine itself); C's guard
//!   refuses the rest, as for every unmapped state-changing route.
//! - `DELETE /api/peer-tokens/delegated/{id}` on C: revokes a token the caller minted there
//!   (A undoes a link-back that B refused).
//!
//! Revocation: the minted token is a child of A's client on C (`client_tokens` `parent`).
//! Revoking A on C (the paired clients list, `DELETE /api/pair/clients/{id}`) revokes B's token
//! too, and C lists B's token as "Linked machine: B (via A)" so it can be revoked alone. A
//! forgetting C (`DELETE /api/peers/{C}` on A) only drops A's own copy of its token, as before,
//! and leaves B's link to C in place until C revokes it.
//!
//! An older C answers 404 or 405. Full access then falls back to handing B the token A holds for
//! C, as before; a lower level is refused with a message to pair B with C directly.

use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, post};
use axum::{Json, Router};
use fondation_protocol::PeerLink;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::FondationRuntime;
use crate::local_guard::{client_tokens, current_client};
use crate::peer_tokens::scopes_for_access;

pub const PATH: &str = fondation_runtime::server::managed_policy::PEER_DELEGATION_PATH;

pub fn router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route(PATH, post(api_mint))
        .route("/api/peer-tokens/delegated/{id}", delete(api_revoke))
        .with_state(rt)
}

#[derive(Deserialize)]
struct MintBody {
    /// The machine the token is for, as the caller names it.
    name: String,
    /// Access level of the link: the token gets [`scopes_for_access`] of it.
    access: Option<String>,
}

fn error(status: StatusCode, message: &str) -> Response {
    (status, Json(json!({ "error": message }))).into_response()
}

async fn api_mint(State(rt): State<Arc<FondationRuntime>>, Json(body): Json<MintBody>) -> Response {
    let access = body.access.as_deref();
    if access.is_some_and(|a| !crate::peer_link_map::ACCESS.contains(&a)) {
        return error(StatusCode::BAD_REQUEST, "Unknown access level.");
    }
    let name: String = body.name.trim().chars().take(80).collect();
    if name.is_empty() {
        return error(
            StatusCode::BAD_REQUEST,
            "Name the machine the token is for.",
        );
    }
    let parent = current_client();
    if parent.as_ref().is_some_and(|g| !g.is_full()) {
        // The guard already refuses it; kept so a route mounted elsewhere stays closed.
        return error(StatusCode::FORBIDDEN, "This needs full access.");
    }
    let label = match &parent {
        Some(g) => format!("Linked machine: {name} (via {})", g.label),
        None => format!("Linked machine: {name}"),
    };
    let clients = client_tokens::for_data_dir(rt.store.data_dir());
    let parent_id = parent.as_ref().map(|g| g.id.as_str());
    match clients.create_with_parent(&label, scopes_for_access(access), parent_id) {
        Ok((token, info)) => {
            tracing::info!(client_id = %info.id, scopes = info.scopes.len(), "peer_token_delegated");
            Json(json!({
                "token": token,
                "client_id": info.id,
                "scopes": info.scopes.iter().map(|s| s.as_str()).collect::<Vec<_>>(),
            }))
            .into_response()
        }
        Err(e) => {
            tracing::warn!(error = %e, "peer_token_not_delegated");
            error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "The token could not be saved.",
            )
        }
    }
}

async fn api_revoke(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    let clients = client_tokens::for_data_dir(rt.store.data_dir());
    let Some(parent) = clients.parent_of(&id) else {
        return error(StatusCode::NOT_FOUND, "No delegated token with this id.");
    };
    // A client revokes only what it minted; this machine itself revokes any.
    if current_client().is_some_and(|g| g.id != parent) {
        return error(StatusCode::NOT_FOUND, "No delegated token with this id.");
    }
    match clients.revoke(&id) {
        Ok(_) => Json(json!({ "revoked": true, "id": id })).into_response(),
        Err(e) => {
            tracing::warn!(error = %e, "peer_token_revoke_not_saved");
            error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "The change could not be saved.",
            )
        }
    }
}

/// The credential a relayed link-back hands to the other machine for `target`: the token
/// itself, and the id to revoke at `target` when the link-back fails.
pub(crate) struct ForTarget {
    pub token: Option<String>,
    pub minted: Option<String>,
}

fn base(target: &PeerLink) -> String {
    target.endpoint.trim().trim_end_matches('/').to_string()
}

/// Asks `target` for a token limited to `access` for the machine `for_name`. Falls back to the
/// token this daemon holds for `target` at full access when `target` is too old or offline.
/// `Err` is `(status, code, detail)` for the link-back answer.
pub(crate) async fn token_for_target(
    rt: &FondationRuntime,
    target: &PeerLink,
    for_name: &str,
    access: Option<&str>,
) -> Result<ForTarget, (StatusCode, &'static str, String)> {
    let full = matches!(access, None | Some("full-access"));
    let held = || crate::peer_tokens::get(rt.store.data_dir(), &target.environment_id);
    let client = crate::peer_tokens::client(rt, &target.environment_id, Duration::from_secs(8));
    let sent = match client {
        Some(c) => Some(
            c.post(format!("{}{PATH}", base(target)))
                .json(&json!({ "name": for_name, "access": access }))
                .send()
                .await,
        ),
        None => None,
    };
    let resp = match sent {
        Some(Ok(r)) => r,
        _ if full => {
            return Ok(ForTarget {
                token: held(),
                minted: None,
            });
        }
        _ => {
            return Err((StatusCode::BAD_GATEWAY, "unreachable", target.name.clone()));
        }
    };
    let status = resp.status();
    if matches!(
        status,
        reqwest::StatusCode::NOT_FOUND | reqwest::StatusCode::METHOD_NOT_ALLOWED
    ) {
        if full {
            return Ok(ForTarget {
                token: held(),
                minted: None,
            });
        }
        tracing::warn!("peer_token_delegation_unsupported");
        return Err((
            StatusCode::CONFLICT,
            "refused",
            format!(
                "{} runs an older version that cannot give {for_name} a token limited to this \
                 access level. Pair {for_name} with {} directly.",
                target.name, target.name
            ),
        ));
    }
    let v: Value = resp.json().await.unwrap_or(Value::Null);
    match (v["token"].as_str(), v["client_id"].as_str()) {
        (Some(t), Some(id)) if status.is_success() => Ok(ForTarget {
            token: Some(t.to_string()),
            minted: Some(id.to_string()),
        }),
        _ => {
            tracing::warn!(status = status.as_u16(), "peer_token_delegation_refused");
            let why = v["error"].as_str().unwrap_or("it refused");
            Err((
                StatusCode::FORBIDDEN,
                "refused",
                format!(
                    "{} did not give {for_name} a token for this link: {why}. Pair {for_name} \
                     with {} directly.",
                    target.name, target.name
                ),
            ))
        }
    }
}

/// Revokes at `target` the token [`token_for_target`] minted there, after a failed link-back.
pub(crate) async fn revoke_at(rt: &FondationRuntime, target: &PeerLink, client_id: &str) {
    let Some(c) = crate::peer_tokens::client(rt, &target.environment_id, Duration::from_secs(8))
    else {
        return;
    };
    let url = format!("{}{PATH}/{client_id}", base(target));
    if !matches!(c.delete(url).send().await, Ok(r) if r.status().is_success()) {
        tracing::warn!("peer_token_delegated_not_revoked");
    }
}
