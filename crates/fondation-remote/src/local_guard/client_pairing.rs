//! Redeeming a pairing link and managing paired clients (security gap A4).
//!
//! - `POST /api/pair/exchange` `{ "secret": "tkt_..." }`: redeems the one-time ticket of a
//!   pairing link and answers `{ token, client_id, label, scopes }`. Open to every peer: the
//!   ticket is the credential (the guard lets this route through without the API token).
//!   When "Approve new devices" asks for it, the first call files a device request
//!   (device_approval.rs) and answers 202 `{ status: "pending", request_id, verification_code,
//!   expires_ms }` without redeeming the ticket; the device calls again with `request_id` until
//!   the Mac approves (the ticket is then redeemed), denies (403) or the request expires (401).
//! - `GET /api/pair/clients`: the paired clients, without any hash.
//! - `DELETE /api/pair/clients/{id}`: revokes a client. Its next request gets 401 and its open
//!   WebSockets are closed.
//!
//! The management routes are for this machine only (loopback, API token) and the tunnel; a client
//! token never reaches them (`client_routes`, checked here again).

use std::collections::HashMap;
use std::sync::{Arc, OnceLock};

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::json;

use super::client_tokens;
use super::{RequestAuth, current_request_auth};
use crate::{FondationRuntime, device_approval, now_ms};

#[derive(Deserialize)]
struct ExchangeBody {
    secret: String,
    /// The device request filed by an earlier call, when approval is required.
    #[serde(default)]
    request_id: Option<String>,
}

const INVALID_LINK: &str = concat!(
    "This pairing link is invalid, expired or already used. Create a new link on the ",
    fondation_platform::host_word!(),
    "."
);

/// Device requests filed for a pairing link: request id to the link's ticket, so a request
/// approved on the Mac only releases the ticket it was filed for. One map per data directory:
/// the clean-up below checks the tickets of one runtime, and must not drop the requests of
/// another runtime in the same process (tests run several).
fn link_requests(rt: &FondationRuntime) -> Arc<Mutex<HashMap<String, String>>> {
    type Maps = HashMap<std::path::PathBuf, Arc<Mutex<HashMap<String, String>>>>;
    static R: OnceLock<Mutex<Maps>> = OnceLock::new();
    let mut maps = R.get_or_init(Mutex::default).lock();
    Arc::clone(maps.entry(rt.store.data_dir().to_path_buf()).or_default())
}

/// When "Approve new devices" asks for this device: None once the Mac approved this ticket's
/// request, else the answer to send now (pending, denied, expired).
fn approval_gate(
    rt: &FondationRuntime,
    secret: &str,
    request_id: Option<&str>,
    from_local_network: bool,
) -> Option<Response> {
    if !device_approval::require_approval(rt, from_local_network) {
        return None;
    }
    let Ok(ticket) = rt.tickets.peek(secret) else {
        tracing::warn!("pairing_exchange_refused");
        return Some(error(StatusCode::UNAUTHORIZED, INVALID_LINK));
    };
    let filed = request_id.filter(|id| {
        link_requests(rt)
            .lock()
            .get(*id)
            .is_some_and(|t| t == secret)
    });
    let request = match filed {
        Some(id) => {
            device_approval::relay_request_status(id).map(|status| (id.to_string(), status))
        }
        None => {
            let r = device_approval::file_link_request(&ticket.session_id, now_ms());
            let map = link_requests(rt);
            let mut filed = map.lock();
            // Requests of tickets that expired or were redeemed meanwhile are dropped.
            filed.retain(|_, t| rt.tickets.peek(t).is_ok());
            filed.insert(r.id.clone(), secret.to_string());
            drop(filed);
            tracing::info!(request_id = %r.id, "pairing_exchange_waits_for_approval");
            return Some(pending(&r.id));
        }
    };
    match request {
        Some((_, status)) if status == "approved" => None,
        Some((id, status)) if status == "pending" => Some(pending(&id)),
        Some((_, status)) if status == "denied" => Some(error(
            StatusCode::FORBIDDEN,
            concat!(
                "The ",
                fondation_platform::host_word!(),
                " declined this device. Ask for a new pairing link."
            ),
        )),
        _ => Some(error(
            StatusCode::UNAUTHORIZED,
            concat!(
                "Nobody approved this device on the ",
                fondation_platform::host_word!(),
                " in time. Create a new link on the ",
                fondation_platform::host_word!(),
                "."
            ),
        )),
    }
}

fn pending(request_id: &str) -> Response {
    let Some(r) = device_approval::request(request_id) else {
        return error(StatusCode::UNAUTHORIZED, INVALID_LINK);
    };
    (
        StatusCode::ACCEPTED,
        Json(json!({
            "status": "pending",
            "request_id": r.id,
            "verification_code": r.verification_code,
            "expires_ms": r.expires_ms,
        })),
    )
        .into_response()
}

fn error(status: StatusCode, message: &str) -> Response {
    (status, Json(json!({ "error": message }))).into_response()
}

async fn api_exchange(
    State(rt): State<Arc<FondationRuntime>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
    Json(body): Json<ExchangeBody>,
) -> Response {
    let secret = body.secret.trim();
    let secret = secret.strip_prefix("secret=").unwrap_or(secret);
    let local = super::from_local_network(&extensions, &headers);
    if let Some(answer) = approval_gate(&rt, secret, body.request_id.as_deref(), local) {
        return answer;
    }
    let Ok(ticket) = rt.tickets.redeem(secret) else {
        tracing::warn!("pairing_exchange_refused");
        return error(StatusCode::UNAUTHORIZED, INVALID_LINK);
    };
    if let Some(id) = &body.request_id {
        link_requests(&rt).lock().remove(id);
    }
    let clients = client_tokens::for_data_dir(rt.store.data_dir());
    match clients.create(&ticket.session_id, ticket.scopes) {
        Ok((token, info)) => {
            tracing::info!(client_id = %info.id, scopes = info.scopes.len(), "client_paired");
            Json(json!({
                "token": token,
                "client_id": info.id,
                "label": info.label,
                "scopes": info.scopes.iter().map(|s| s.as_str()).collect::<Vec<_>>(),
            }))
            .into_response()
        }
        Err(e) => {
            tracing::warn!(error = %e, "client_token_not_saved");
            error(
                StatusCode::INTERNAL_SERVER_ERROR,
                concat!(
                    "The ",
                    fondation_platform::host_word!(),
                    " could not save this device. Try again."
                ),
            )
        }
    }
}

/// Management is refused to a client token (the guard already refuses it; kept here so a route
/// mounted elsewhere stays closed).
fn management_refused() -> Option<Response> {
    matches!(current_request_auth(), Some(RequestAuth::Client(_))).then(|| {
        error(
            StatusCode::FORBIDDEN,
            concat!(
                "Pairing is managed on the ",
                fondation_platform::host_word!(),
                " itself, not from a paired device."
            ),
        )
    })
}

async fn api_list(State(rt): State<Arc<FondationRuntime>>) -> Response {
    if let Some(r) = management_refused() {
        return r;
    }
    let clients = client_tokens::for_data_dir(rt.store.data_dir()).list();
    Json(json!({ "clients": clients })).into_response()
}

async fn api_revoke(State(rt): State<Arc<FondationRuntime>>, Path(id): Path<String>) -> Response {
    if let Some(r) = management_refused() {
        return r;
    }
    match client_tokens::for_data_dir(rt.store.data_dir()).revoke(&id) {
        Ok(true) => {
            tracing::info!(client_id = %id, "client_revoked");
            Json(json!({ "revoked": true, "id": id })).into_response()
        }
        Ok(false) => error(StatusCode::NOT_FOUND, "No paired client with this id."),
        Err(e) => {
            tracing::warn!(error = %e, "client_revoke_not_saved");
            error(
                StatusCode::INTERNAL_SERVER_ERROR,
                concat!(
                    "The ",
                    fondation_platform::host_word!(),
                    " could not save the change. Try again."
                ),
            )
        }
    }
}

pub fn client_pairing_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route(super::client_routes::EXCHANGE_PATH, post(api_exchange))
        .route("/api/pair/clients", get(api_list))
        .route("/api/pair/clients/{id}", delete(api_revoke))
        .with_state(rt)
}
