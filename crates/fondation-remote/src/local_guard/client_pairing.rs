//! Redeeming a pairing link and managing paired clients (security gap A4).
//!
//! - `POST /api/pair/exchange` `{ "secret": "tkt_..." }`: redeems the one-time ticket of a
//!   pairing link and answers `{ token, client_id, label, scopes }`. Open to every peer: the
//!   ticket is the credential (the guard lets this route through without the API token).
//! - `GET /api/pair/clients`: the paired clients, without any hash.
//! - `DELETE /api/pair/clients/{id}`: revokes a client. Its next request gets 401 and its open
//!   WebSockets are closed.
//!
//! The management routes are for this machine only (loopback, API token) and the tunnel; a client
//! token never reaches them (`client_routes`, checked here again).

use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::json;

use super::client_tokens;
use super::{RequestAuth, current_request_auth};
use crate::FondationRuntime;

#[derive(Deserialize)]
struct ExchangeBody {
    secret: String,
}

fn error(status: StatusCode, message: &str) -> Response {
    (status, Json(json!({ "error": message }))).into_response()
}

async fn api_exchange(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<ExchangeBody>,
) -> Response {
    let secret = body.secret.trim();
    let secret = secret.strip_prefix("secret=").unwrap_or(secret);
    let Ok(ticket) = rt.tickets.redeem(secret) else {
        tracing::warn!("pairing_exchange_refused");
        return error(
            StatusCode::UNAUTHORIZED,
            "This pairing link is invalid, expired or already used. Create a new link on the Mac.",
        );
    };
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
                "The Mac could not save this device. Try again.",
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
            "Pairing is managed on the Mac itself, not from a paired device.",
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
                "The Mac could not save the change. Try again.",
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
